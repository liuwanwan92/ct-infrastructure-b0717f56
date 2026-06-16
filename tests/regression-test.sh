#!/usr/bin/env bash
# ============================================================
#  BitDive — Regression / Config Validation Tests
#
#  Validates compose files, .env, nginx config, certificates,
#  and init ordering WITHOUT a running deployment.
#  Run this BEFORE deploying or after changing any config file.
#
#  Usage:
#    bash regression-test.sh [OPTIONS]
#
#  Options:
#    --env FILE       Path to .env (default: auto-detect)
#    --compose FILE   Path to docker-compose.yml (default: auto-detect)
#    --strict         Fail on warnings too
#    -v, --verbose    Show detailed output
#
#  Exit codes:
#    0  All checks passed
#    1  One or more checks failed
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

ENV_FILE=""
COMPOSE_FILE=""
STRICT=false
VERBOSE=false

PASS_COUNT=0; FAIL_COUNT=0; WARN_COUNT=0

# Argument parsing
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)      ENV_FILE="$2"; shift 2 ;;
    --compose)  COMPOSE_FILE="$2"; shift 2 ;;
    --strict)   STRICT=true; shift ;;
    -v|--verbose) VERBOSE=true; shift ;;
    -h|--help)
      sed -n '2,18p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

pass() { ((PASS_COUNT++)) || true; echo -e "  ${GREEN}[PASS]${NC} $1"; }
fail() { ((FAIL_COUNT++)) || true; echo -e "  ${RED}[FAIL]${NC} $1"; [[ -n "${2:-}" ]] && echo -e "         ${CYAN}→${NC} $2"; }
warn() { ((WARN_COUNT++)) || true; echo -e "  ${YELLOW}[WARN]${NC} $1"; }
section() { echo -e "\n${BOLD}=== $1 ===${NC}"; }

# ----------------------------------------------------------------
#  Auto-detect files
# ----------------------------------------------------------------
detect_files() {
  if [[ -z "$COMPOSE_FILE" ]]; then
    for c in "$PROJECT_ROOT/docker-compose/docker-compose.yml" "$SCRIPT_DIR/../docker-compose/docker-compose.yml"; do
      if [[ -f "$c" ]]; then COMPOSE_FILE="$c"; break; fi
    done
  fi
  if [[ -z "$ENV_FILE" ]]; then
    for e in "$PROJECT_ROOT/docker-compose/.env" "$(dirname "$COMPOSE_FILE")/.env"; do
      if [[ -f "$e" ]]; then ENV_FILE="$e"; break; fi
    done
  fi
  if [[ -z "$COMPOSE_FILE" ]]; then
    fail "Cannot find docker-compose.yml" "Use --compose to specify path"
    exit 1
  fi
}

# ----------------------------------------------------------------
#  Test 1: Compose file syntax & structure
# ----------------------------------------------------------------
test_compose_syntax() {
  section "Compose File Syntax & Structure"

  # YAML validity (via docker compose config)
  if docker compose -f "$COMPOSE_FILE" config --quiet 2>/dev/null || \
     docker-compose -f "$COMPOSE_FILE" config --quiet 2>/dev/null; then
    pass "docker-compose.yml is valid YAML"
  else
    # Might fail if .env is missing — try with env-file
    if [[ -n "$ENV_FILE" ]]; then
      if docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" config --quiet 2>/dev/null; then
        pass "docker-compose.yml is valid (with .env)"
      else
        fail "docker-compose.yml has syntax errors" \
          "Run 'docker compose -f $COMPOSE_FILE config' for details"
      fi
    else
      warn "Cannot validate compose syntax: no .env file and compose uses variable substitution"
    fi
  fi

  # Required services exist
  local required_services=(
    "vault" "postgres" "clickhouse" "minio" "keycloak"
    "nginx" "monitoring-api" "flink_load" "file-acceptor"
    "frontend" "mcp-server" "bitdive-llm-api"
  )
  local compose_content
  compose_content=$(cat "$COMPOSE_FILE")
  for svc in "${required_services[@]}"; do
    if echo "$compose_content" | grep -qE "^\s+${svc}:"; then
      pass "Service '$svc' defined in compose file"
    else
      fail "Service '$svc' NOT found in compose file" "Was it removed or renamed?"
    fi
  done

  # Required init containers
  local init_services=(
    "init-db-ssl" "init-container-ssl" "init-clickhouse-collections"
    "init-db-clickhouse" "init-db-postgres" "init-keycloak-import"
  )
  for svc in "${init_services[@]}"; do
    if echo "$compose_content" | grep -qE "^\s+${svc}:"; then
      pass "Init container '$svc' defined"
    else
      fail "Init container '$svc' NOT found" "Initialization pipeline may be broken"
    fi
  done

  # Network definition
  if echo "$compose_content" | grep -qE "^\s+flink-network:"; then
    pass "Network 'flink-network' defined"
  else
    fail "Network 'flink-network' not defined" "All services need this network"
  fi

  # All services use flink-network
  local services_without_network=()
  for svc in "postgres" "clickhouse" "minio" "keycloak" "monitoring-api" "nginx"; do
    # Extract ~40 lines after the service definition and check for flink-network
    if ! grep -A 60 "^  ${svc}:" "$COMPOSE_FILE" | head -60 | grep -q "flink-network"; then
      services_without_network+=("$svc")
    fi
  done
  if [[ ${#services_without_network[@]} -eq 0 ]]; then
    pass "All critical services use flink-network"
  else
    fail "Services not on flink-network: ${services_without_network[*]}" \
      "Services not on the same network cannot communicate"
  fi
}

# ----------------------------------------------------------------
#  Test 2: Init ordering / depends_on chain
# ----------------------------------------------------------------
test_init_ordering() {
  section "Initialization Ordering (depends_on chain)"

  # Helper: extract ~60 lines after a service definition for analysis
  svc_block() { grep -A 60 "^  $1:" "$COMPOSE_FILE" | head -60; }

  # Verify the critical dependency chain
  # vault → init-clickhouse-collections → init-db-ssl → init-db-clickhouse → init-db-postgres → init-container-ssl

  # init-clickhouse-collections depends on clickhouse
  if svc_block "init-clickhouse-collections" | grep -q "clickhouse"; then
    pass "init-clickhouse-collections depends on clickhouse"
  else
    fail "init-clickhouse-collections must depend on clickhouse"
  fi

  # init-db-ssl depends on init-clickhouse-collections, postgres, clickhouse
  local init_db_ssl_block
  init_db_ssl_block=$(svc_block "init-db-ssl")
  for dep in "init-clickhouse-collections" "postgres" "clickhouse"; do
    if echo "$init_db_ssl_block" | grep -q "$dep"; then
      pass "init-db-ssl depends on $dep"
    else
      fail "init-db-ssl must depend on $dep" "Certificate permission setup needs DBs running"
    fi
  done

  # init-db-clickhouse depends on init-clickhouse-collections
  if svc_block "init-db-clickhouse" | grep -q "init-clickhouse-collections"; then
    pass "init-db-clickhouse depends on init-clickhouse-collections"
  else
    fail "init-db-clickhouse must depend on init-clickhouse-collections"
  fi

  # init-db-postgres depends on init-db-clickhouse
  if svc_block "init-db-postgres" | grep -q "init-db-clickhouse"; then
    pass "init-db-postgres depends on init-db-clickhouse"
  else
    fail "init-db-postgres must depend on init-db-clickhouse" "PG migrations should run after CH migrations"
  fi

  # init-container-ssl (barrier) depends on init-db-postgres + all app services
  local barrier_block
  barrier_block=$(svc_block "init-container-ssl")
  for dep in "init-db-postgres" "minio" "keycloak" "monitoring-api" "nginx"; do
    if echo "$barrier_block" | grep -q "$dep"; then
      pass "init-container-ssl barrier depends on $dep"
    else
      fail "init-container-ssl must depend on $dep" "Barrier container must wait for all services"
    fi
  done

  # nginx depends on all upstream services
  local nginx_block
  nginx_block=$(svc_block "nginx")
  for dep in "keycloak" "monitoring-api" "minio" "frontend" "mcp-server"; do
    if echo "$nginx_block" | grep -q "$dep"; then
      pass "nginx depends on $dep"
    else
      fail "nginx must depend on $dep" "Nginx proxies to $dep, so it must start after it"
    fi
  done

  # keycloak depends on init-keycloak-import
  if svc_block "keycloak" | grep -q "init-keycloak-import"; then
    pass "keycloak depends on init-keycloak-import"
  else
    fail "keycloak must depend on init-keycloak-import" "Realm file must be ready before Keycloak starts"
  fi

  # flink_load depends on minio
  if svc_block "flink_load" | grep -q "minio"; then
    pass "flink_load depends on minio"
  else
    fail "flink_load must depend on minio"
  fi

  # file-acceptor depends on minio
  if svc_block "file-acceptor" | grep -q "minio"; then
    pass "file-acceptor depends on minio"
  else
    fail "file-acceptor must depend on minio"
  fi
}

# ----------------------------------------------------------------
#  Test 3: .env file validation
# ----------------------------------------------------------------
test_env_file() {
  section ".env File Validation"

  if [[ -z "$ENV_FILE" || ! -f "$ENV_FILE" ]]; then
    warn "No .env file found, skipping env validation"
    return 0
  fi

  pass ".env file found: $ENV_FILE"

  # Load env (clean Windows line endings)
  local env_content
  env_content=$(sed 's/\r$//' "$ENV_FILE")

  # Required variables
  local required_vars=(
    "SERVER_NAME" "SERVER_IP"
    "VAULT_ADDR" "VAULT_ADDR_CONTAINER" "VAULT_LOGIN" "VAULT_PASSWORD"
    "POSTGRES_USER" "POSTGRES_PASSWORD" "POSTGRES_DB" "POSTGRES_HOST" "POSTGRES_PORT"
    "CLICKHOUSE_USER" "CLICKHOUSE_PASSWORD" "CLICKHOUSE_HOST" "CLICKHOUSE_DB" "CLICKHOUSE_PORT"
    "CLICKHOUSE_PG_USER_PASSWORD"
    "MINIO_ROOT_USER" "MINIO_ROOT_PASSWORD" "MINIO_ENDPOINT"
    "KEYCLOAK_ADMIN" "KEYCLOAK_ADMIN_PASSWORD" "KEYCLOAK_DB_URL"
    "KEYCLOAK_KEY_STORE_PASSWORD" "KEYCLOAK_TRUST_STORE_PASSWORD"
    "TOKEN_SECRET"
    "VAULT_CERT_DB_COMMON_NAME" "VAULT_CERT_DB_ALT_NAME"
  )

  local missing_vars=()
  for var in "${required_vars[@]}"; do
    if ! echo "$env_content" | grep -qE "^${var}="; then
      missing_vars+=("$var")
    fi
  done

  if [[ ${#missing_vars[@]} -eq 0 ]]; then
    pass "All ${#required_vars[@]} required variables present in .env"
  else
    fail "Missing variables in .env: ${missing_vars[*]}" \
      "Re-run deploy.sh or add them manually"
  fi

  # Check for empty values in critical vars
  local empty_critical=()
  for var in "POSTGRES_PASSWORD" "CLICKHOUSE_PASSWORD" "MINIO_ROOT_PASSWORD" \
             "KEYCLOAK_ADMIN_PASSWORD" "VAULT_PASSWORD" "TOKEN_SECRET"; do
    local val
    val=$(echo "$env_content" | grep "^${var}=" | cut -d= -f2- || echo "")
    if [[ -z "$val" ]]; then
      empty_critical+=("$var")
    fi
  done

  if [[ ${#empty_critical[@]} -eq 0 ]]; then
    pass "No empty critical passwords"
  else
    fail "Empty critical values: ${empty_critical[*]}" \
      "Run deploy.sh to generate passwords, or fill in manually"
  fi

  # Cross-reference: KEYCLOAK_DB_URL should reference POSTGRES_HOST
  local kc_db_url
  kc_db_url=$(echo "$env_content" | grep "^KEYCLOAK_DB_URL=" | cut -d= -f2- || echo "")
  local pg_host
  pg_host=$(echo "$env_content" | grep "^POSTGRES_HOST=" | cut -d= -f2- || echo "")
  if [[ -n "$kc_db_url" && -n "$pg_host" ]]; then
    if echo "$kc_db_url" | grep -q "$pg_host"; then
      pass "KEYCLOAK_DB_URL references POSTGRES_HOST ($pg_host)"
    else
      fail "KEYCLOAK_DB_URL does not reference POSTGRES_HOST" \
        "KC URL: $kc_db_url | PG Host: $pg_host. Keycloak won't connect to the right DB."
    fi
  fi

  # VAULT_ADDR_CONTAINER should reference vault-server
  local vault_container
  vault_container=$(echo "$env_content" | grep "^VAULT_ADDR_CONTAINER=" | cut -d= -f2- || echo "")
  if echo "$vault_container" | grep -q "vault-server"; then
    pass "VAULT_ADDR_CONTAINER references vault-server"
  else
    fail "VAULT_ADDR_CONTAINER should reference vault-server container" \
      "Current value: $vault_container"
  fi

  # MINIO_ENDPOINT should reference minio container
  local minio_ep
  minio_ep=$(echo "$env_content" | grep "^MINIO_ENDPOINT=" | cut -d= -f2- || echo "")
  if echo "$minio_ep" | grep -q "minio"; then
    pass "MINIO_ENDPOINT references minio container"
  else
    fail "MINIO_ENDPOINT should reference minio container hostname" \
      "Current value: $minio_ep"
  fi
}

# ----------------------------------------------------------------
#  Test 4: Nginx configuration validation
# ----------------------------------------------------------------
test_nginx_config() {
  section "Nginx Configuration"

  local nginx_conf
  local compose_dir
  compose_dir="$(dirname "$COMPOSE_FILE")"
  nginx_conf="$compose_dir/nginx/default.conf"

  if [[ ! -f "$nginx_conf" ]]; then
    fail "Nginx config not found at $nginx_conf"
    return 0
  fi
  pass "Nginx config file found"

  local conf_content
  conf_content=$(cat "$nginx_conf")

  # Check all required upstream locations
  local required_locations=(
    "proxy_pass http://frontend:80"
    "proxy_pass https://monitoring-api:8083"
    "proxy_pass http://flink_load_minio:62049"
    "proxy_pass http://file-acceptor:8082"
    "proxy_pass https://vault-server:8200"
    "keycloak:8443"
    "proxy_pass http://mcp-server:8089"
  )

  for loc in "${required_locations[@]}"; do
    if echo "$conf_content" | grep -q "$loc"; then
      # Extract upstream name for display
      local upstream
      upstream=$(echo "$loc" | grep -oE '[a-z_-]+:[0-9]+' | head -1 || echo "$loc")
      pass "Nginx route to ${upstream:-$loc}"
    else
      fail "Nginx missing route: $loc" "Check default.conf for missing upstream"
    fi
  done

  # SSL config
  if echo "$conf_content" | grep -q "ssl_certificate"; then
    pass "Nginx SSL certificate configured"
  else
    fail "Nginx missing ssl_certificate directive"
  fi

  # Server name uses variable
  if echo "$conf_content" | grep -q 'SERVER_NAME\|server_name'; then
    pass "Nginx server_name configured"
  else
    warn "Nginx server_name may not be set"
  fi

  # Docker DNS resolver
  if echo "$conf_content" | grep -q "resolver 127.0.0.11"; then
    pass "Nginx uses Docker DNS resolver (127.0.0.11)"
  else
    warn "Nginx may not use Docker DNS resolver — container IP changes after restart could break routing"
  fi

  # Check for trailing slash issues in proxy_pass (common mistake)
  if echo "$conf_content" | grep -E "location.*/\s*\{" | while read -r line; do
    # Check if corresponding proxy_pass has matching trailing slash behavior
    true  # This is complex; skip for now
  done; then
    true
  fi
}

# ----------------------------------------------------------------
#  Test 5: Volume mounts & file references
# ----------------------------------------------------------------
test_volume_mounts() {
  section "Volume Mounts & File References"

  local compose_dir
  compose_dir="$(dirname "$COMPOSE_FILE")"

  # Check that referenced config directories exist
  local required_dirs=(
    "nginx"
    "postgresConfig"
    "clickhouse_config"
    "configVault"
  )
  for dir in "${required_dirs[@]}"; do
    if [[ -d "$compose_dir/$dir" ]]; then
      pass "Config directory exists: $dir/"
    else
      fail "Config directory missing: $dir/" "Compose file references this directory"
    fi
  done

  # PostgreSQL config files
  for f in "postgresConfig/postgresql.conf" "postgresConfig/pg_hba.conf"; do
    if [[ -f "$compose_dir/$f" ]]; then
      pass "PostgreSQL config exists: $f"
    else
      fail "PostgreSQL config missing: $f" "Compose mounts this file"
    fi
  done

  # Vault config
  if [[ -f "$compose_dir/configVault/config.hcl" ]]; then
    pass "Vault config.hcl exists"
  else
    fail "Vault config.hcl missing"
  fi

  # Keycloak realm template
  if [[ -f "$compose_dir/importsKeyCloak/realm-export-default.json" ]]; then
    pass "Keycloak realm template exists"
    # Check it contains SERVER_NAME placeholder
    if grep -q 'SERVER_NAME' "$compose_dir/importsKeyCloak/realm-export-default.json"; then
      pass "Keycloak realm template contains \$SERVER_NAME placeholder"
    else
      warn "Keycloak realm template may not use \$SERVER_NAME substitution"
    fi
  else
    fail "Keycloak realm template missing at importsKeyCloak/realm-export-default.json"
  fi

  # Nginx SSL certs (fullchain.pem, privkey.pem)
  if [[ -f "$compose_dir/nginx/fullchain.pem" && -f "$compose_dir/nginx/privkey.pem" ]]; then
    pass "Nginx SSL certificate files exist"
  else
    warn "Nginx SSL cert files not found in $compose_dir/nginx/ (may be generated at deploy time)"
  fi

  # ClickHouse config files
  local ch_configs=(
    "clickhouse_config/config.d/ssl.xml"
    "clickhouse_config/config.d/disable-insecure.xml"
    "clickhouse_config/users.d/admin.xml"
  )
  for f in "${ch_configs[@]}"; do
    if [[ -f "$compose_dir/$f" ]]; then
      pass "ClickHouse config exists: $f"
    else
      fail "ClickHouse config missing: $f"
    fi
  done
}

# ----------------------------------------------------------------
#  Test 6: Certificate chain consistency
# ----------------------------------------------------------------
test_certificates() {
  section "Certificate Chain & SSL Consistency"

  local compose_dir
  compose_dir="$(dirname "$COMPOSE_FILE")"
  local ssl_base="$compose_dir/vault/ssl"

  if [[ ! -d "$ssl_base" ]]; then
    warn "SSL directory not found at $ssl_base (may be created at deploy time)"
    return 0
  fi

  pass "SSL base directory exists"

  # Check each service's cert triplet (cert + key + CA)
  local cert_services=("postgres-server" "clickhouse-server" "frontend")
  for svc in "${cert_services[@]}"; do
    local svc_dir="$ssl_base/$svc"
    if [[ -d "$svc_dir" ]]; then
      local has_cert=false has_key=false has_ca=false
      [[ -f "$svc_dir/server.crt" ]] && has_cert=true
      [[ -f "$svc_dir/server.key" ]] && has_key=true
      [[ -f "$svc_dir/ca.crt" ]] && has_ca=true

      if $has_cert && $has_key && $has_ca; then
        pass "$svc: cert + key + CA present"

        # Verify cert matches key
        local cert_mod key_mod
        cert_mod=$(openssl x509 -in "$svc_dir/server.crt" -noout -modulus 2>/dev/null | md5sum || echo "")
        key_mod=$(openssl rsa -in "$svc_dir/server.key" -noout -modulus 2>/dev/null | md5sum || echo "")
        if [[ -n "$cert_mod" && -n "$key_mod" && "$cert_mod" == "$key_mod" ]]; then
          pass "$svc: certificate matches private key"
        else
          fail "$svc: certificate does NOT match private key" \
            "Regenerate certificates via vault-init.sh"
        fi

        # Verify cert is signed by CA
        if openssl verify -CAfile "$svc_dir/ca.crt" "$svc_dir/server.crt" &>/dev/null; then
          pass "$svc: certificate is signed by CA"
        else
          fail "$svc: certificate NOT signed by its CA" \
            "Certificate chain is broken. Re-run vault-init.sh."
        fi
      else
        local missing=()
        $has_cert || missing+=("server.crt")
        $has_key || missing+=("server.key")
        $has_ca || missing+=("ca.crt")
        fail "$svc: missing SSL files: ${missing[*]}" \
          "vault-init.sh may not have completed certificate issuance for $svc"
      fi
    else
      warn "$svc: SSL directory not found (certs may not be generated yet)"
    fi
  done

  # Check JKS files for Keycloak
  for jks_dir in "postgres-client-keycloak" "keycloak-https"; do
    local dir="$ssl_base/$jks_dir"
    if [[ -d "$dir" ]]; then
      if [[ -f "$dir/keystore.jks" && -f "$dir/truststore.jks" ]]; then
        pass "$jks_dir: keystore.jks + truststore.jks present"
      else
        local missing=()
        [[ -f "$dir/keystore.jks" ]] || missing+=("keystore.jks")
        [[ -f "$dir/truststore.jks" ]] || missing+=("truststore.jks")
        fail "$jks_dir: missing JKS files: ${missing[*]}" \
          "Keycloak requires these for SSL. Check vault-init.sh JKS generation."
      fi
    fi
  done

  # Check pg_hba.conf SSL requirements
  local pg_hba="$compose_dir/postgresConfig/pg_hba.conf"
  if [[ -f "$pg_hba" ]]; then
    if grep -q "hostssl" "$pg_hba"; then
      pass "pg_hba.conf has hostssl entries (SSL-required connections configured)"
    else
      warn "pg_hba.conf has no hostssl entries — Keycloak SSL connection may fail"
    fi

    if grep -q "cert clientcert=verify-full" "$pg_hba"; then
      pass "pg_hba.conf has mutual TLS entries (client cert verification)"
    else
      warn "pg_hba.conf missing mutual TLS entries — external SSL connections may fail"
    fi
  fi
}

# ----------------------------------------------------------------
#  Test 7: PostgreSQL config validation
# ----------------------------------------------------------------
test_postgres_config() {
  section "PostgreSQL Configuration"

  local compose_dir
  compose_dir="$(dirname "$COMPOSE_FILE")"
  local pg_conf="$compose_dir/postgresConfig/postgresql.conf"

  if [[ ! -f "$pg_conf" ]]; then
    warn "postgresql.conf not found, skipping"
    return 0
  fi

  local content
  content=$(cat "$pg_conf")

  # SSL enabled
  if echo "$content" | grep -qE "^ssl\s*=\s*on"; then
    pass "postgresql.conf: SSL enabled"
  else
    fail "postgresql.conf: SSL not enabled" "Add 'ssl = on' to postgresql.conf"
  fi

  # pg_cron preloaded
  if echo "$content" | grep -q "pg_cron"; then
    pass "postgresql.conf: pg_cron configured"
  else
    warn "postgresql.conf: pg_cron not in shared_preload_libraries"
  fi

  # Listen on all interfaces (needed for container networking)
  if echo "$content" | grep -qE "listen_addresses\s*=\s*'\*'"; then
    pass "postgresql.conf: listen_addresses = '*'"
  else
    warn "postgresql.conf: listen_addresses may not allow container connections"
  fi

  # Check pg_hba.conf for Keycloak connection
  local pg_hba="$compose_dir/postgresConfig/pg_hba.conf"
  if [[ -f "$pg_hba" ]]; then
    if grep -q "keycloak" "$pg_hba"; then
      pass "pg_hba.conf: Keycloak database access rule exists"
    else
      fail "pg_hba.conf: No rule for Keycloak database access" \
        "Keycloak needs a hostssl entry for the keycloak database"
    fi

    if grep -q "clickhouse_user" "$pg_hba"; then
      pass "pg_hba.conf: clickhouse_user access rule exists"
    else
      fail "pg_hba.conf: No rule for clickhouse_user" \
        "ClickHouse needs to connect as clickhouse_user for federated queries"
    fi
  fi
}

# ----------------------------------------------------------------
#  Test 8: Dockerfile validation
# ----------------------------------------------------------------
test_dockerfiles() {
  section "Dockerfiles & Images"

  local compose_dir
  compose_dir="$(dirname "$COMPOSE_FILE")"

  # Check referenced Dockerfiles exist
  local dockerfiles=(
    "DockerfilePostgres"
    "DockerfileVault"
    "bitdive-llm/Dockerfile"
  )
  for df in "${dockerfiles[@]}"; do
    if [[ -f "$compose_dir/$df" ]]; then
      pass "Dockerfile exists: $df"
    else
      warn "Dockerfile not found: $df (may use pre-built images)"
    fi
  done

  # Check Docker-in-Docker setup
  local dind_dir="$PROJECT_ROOT/docker_local"
  if [[ -d "$dind_dir" ]]; then
    if [[ -f "$dind_dir/Dockerfile" ]]; then
      pass "Docker-in-Docker Dockerfile exists"
    fi
    if [[ -f "$dind_dir/start.sh" ]]; then
      pass "Docker-in-Docker start.sh exists"

      # Verify start.sh has the 3-phase startup
      local start_content
      start_content=$(cat "$dind_dir/start.sh")
      if echo "$start_content" | grep -q "vault" && \
         echo "$start_content" | grep -q "init-db-ssl" && \
         echo "$start_content" | grep -q "init-container-ssl"; then
        pass "start.sh has correct 3-phase startup sequence"
      else
        fail "start.sh missing required startup phases" \
          "Must start: vault → init-db-ssl → init-container-ssl"
      fi
    fi
  fi
}

# ----------------------------------------------------------------
#  Test 9: Deploy script validation
# ----------------------------------------------------------------
test_deploy_script() {
  section "Deploy Script"

  local deploy_script="$PROJECT_ROOT/deploy.sh"
  if [[ ! -f "$deploy_script" ]]; then
    warn "deploy.sh not found at project root"
    return 0
  fi
  pass "deploy.sh exists"

  local content
  content=$(cat "$deploy_script")

  # Check 3-phase startup
  if echo "$content" | grep -q "up -d vault" && \
     echo "$content" | grep -q "up -d init-db-ssl" && \
     echo "$content" | grep -q "up -d init-container-ssl"; then
    pass "deploy.sh has correct 3-phase startup"
  else
    fail "deploy.sh missing required startup phases" \
      "Must use: vault → init-db-ssl → init-container-ssl"
  fi

  # Check password generation
  if echo "$content" | grep -q "generate_password"; then
    pass "deploy.sh generates random passwords"
  else
    warn "deploy.sh may not generate random passwords"
  fi

  # Check .env backup
  if echo "$content" | grep -q "backup"; then
    pass "deploy.sh backs up existing .env"
  else
    warn "deploy.sh does not backup existing .env"
  fi

  # Check for wait/sleep between phases (fragile but needed)
  if echo "$content" | grep -qE "sleep [0-9]+"; then
    pass "deploy.sh has wait periods between phases"
    warn "deploy.sh uses fixed sleep timers — consider adding acceptance-test.sh as a post-deploy check"
  fi
}

# ----------------------------------------------------------------
#  Main
# ----------------------------------------------------------------
main() {
  detect_files

  echo -e "${BOLD}"
  echo "  BitDive Regression Test Suite"
  echo "  Compose:  $COMPOSE_FILE"
  echo "  Env:      ${ENV_FILE:-(not found)}"
  echo "  Mode:     $(if $STRICT; then echo 'strict (warnings = failures)'; else echo 'normal'; fi)"
  echo -e "${NC}"

  test_compose_syntax
  test_init_ordering
  test_env_file
  test_nginx_config
  test_volume_mounts
  test_certificates
  test_postgres_config
  test_dockerfiles
  test_deploy_script

  # Summary
  echo ""
  echo -e "${BOLD}============================================================${NC}"
  echo -e "${BOLD}  Regression Test Summary${NC}"
  echo -e "${BOLD}============================================================${NC}"
  echo -e "  ${GREEN}PASS: $PASS_COUNT${NC}   ${RED}FAIL: $FAIL_COUNT${NC}   ${YELLOW}WARN: $WARN_COUNT${NC}"
  echo ""

  local effective_fails=$FAIL_COUNT
  if $STRICT; then
    effective_fails=$((FAIL_COUNT + WARN_COUNT))
  fi

  if [[ $effective_fails -eq 0 ]]; then
    echo -e "  ${GREEN}${BOLD}All regression checks passed!${NC}"
  else
    echo -e "  ${RED}${BOLD}$effective_fails issue(s) found.${NC}"
  fi
  echo -e "${BOLD}============================================================${NC}"

  if [[ $effective_fails -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main
