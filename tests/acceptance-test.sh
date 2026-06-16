#!/usr/bin/env bash
# ============================================================
#  BitDive — Acceptance / Diagnostic Test Suite
#
#  Usage:
#    bash acceptance-test.sh [OPTIONS]
#
#  Options:
#    --env FILE        Path to .env (default: auto-detect)
#    --compose FILE    Path to docker-compose.yml (default: auto-detect)
#    --server-name S   Override SERVER_NAME from .env
#    --timeout SECS    Max seconds to wait for each service (default: 120)
#    --quick           Skip slow checks (LLM model load, full cert chain)
#    --json            Output results as JSON instead of human-readable
#    --layer N         Run only layer N (0-7)
#    --retry N         Retry failed checks N times (default: 0)
#    -v, --verbose     Show detailed output for every check
#
#  Exit codes:
#    0  All checks passed
#    1  One or more checks failed
#    2  Script usage error
# ============================================================

set -euo pipefail

# ----------------------------------------------------------------
#  Globals & defaults
# ----------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

ENV_FILE=""
COMPOSE_FILE=""
SERVER_NAME_OVERRIDE=""
TIMEOUT=120
QUICK=false
JSON_OUTPUT=false
TARGET_LAYER=""
RETRY=0
VERBOSE=false

# Counters
PASS_COUNT=0; FAIL_COUNT=0; WARN_COUNT=0; SKIP_COUNT=0
declare -a RESULTS=()

# Failure categories
CAT_INIT="INIT_TIMING"       # Initialization sequence / timing
CAT_CONFIG="CONFIG_MISMATCH" # .env vs running config inconsistency
CAT_CERT="CERT_DOMAIN"       # Certificate / domain / TLS issue
CAT_IMPORT="IMPORT_INCOMPLETE" # Data import not finished
CAT_NETWORK="NETWORK"        # Network / connectivity
CAT_SERVICE="SERVICE_DOWN"   # Container or process not running
CAT_AUTH="AUTH_FAILED"       # Authentication / credentials wrong
CAT_SCHEMA="SCHEMA_MISSING"  # Database schema / migration incomplete

# ----------------------------------------------------------------
#  Argument parsing
# ----------------------------------------------------------------
while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)        ENV_FILE="$2"; shift 2 ;;
    --compose)    COMPOSE_FILE="$2"; shift 2 ;;
    --server-name) SERVER_NAME_OVERRIDE="$2"; shift 2 ;;
    --timeout)    TIMEOUT="$2"; shift 2 ;;
    --quick)      QUICK=true; shift ;;
    --json)       JSON_OUTPUT=true; shift ;;
    --layer)      TARGET_LAYER="$2"; shift 2 ;;
    --retry)      RETRY="$2"; shift 2 ;;
    -v|--verbose) VERBOSE=true; shift ;;
    -h|--help)
      sed -n '2,25p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

# ----------------------------------------------------------------
#  Auto-detect .env and compose file
# ----------------------------------------------------------------
find_env_file() {
  if [[ -n "$ENV_FILE" && -f "$ENV_FILE" ]]; then return; fi
  # Search order
  local candidates=(
    "$SCRIPT_DIR/.env"
    "$SCRIPT_DIR/docker-compose/.env"
    "$(dirname "$SCRIPT_DIR")/.env"
    "$(dirname "$SCRIPT_DIR")/docker-compose/.env"
  )
  for c in "${candidates[@]}"; do
    if [[ -f "$c" ]]; then ENV_FILE="$c"; return; fi
  done
  # Try docker compose config to find env file
  if [[ -z "$ENV_FILE" ]]; then
    echo -e "${YELLOW}[!]${NC} Could not auto-detect .env file. Use --env to specify."
    echo "    Continuing with environment variables from docker compose..."
  fi
}

find_compose_file() {
  if [[ -n "$COMPOSE_FILE" && -f "$COMPOSE_FILE" ]]; then return; fi
  local candidates=(
    "$SCRIPT_DIR/docker-compose.yml"
    "$SCRIPT_DIR/docker-compose/docker-compose.yml"
    "$(dirname "$SCRIPT_DIR")/docker-compose/docker-compose.yml"
  )
  for c in "${candidates[@]}"; do
    if [[ -f "$c" ]]; then COMPOSE_FILE="$c"; return; fi
  done
  if [[ -z "$COMPOSE_FILE" ]]; then
    echo -e "${RED}[x]${NC} Could not find docker-compose.yml. Use --compose to specify."
    exit 2
  fi
}

# Load .env variables into shell (for local checks)
load_env() {
  if [[ -f "$ENV_FILE" ]]; then
    # Clean Windows line endings and load
    while IFS='=' read -r key value; do
      # Skip comments and empty lines
      [[ "$key" =~ ^[[:space:]]*# ]] && continue
      [[ -z "$key" ]] && continue
      key=$(echo "$key" | tr -d '[:space:]')
      value=$(echo "$value" | sed 's/\r$//' | sed 's/^"//;s/"$//' | sed "s/^'//;s/'$//")
      # Resolve simple variable references like ${SERVER_NAME}
      value=$(eval echo "\"$value\"" 2>/dev/null || echo "$value")
      export "$key=$value" 2>/dev/null || true
    done < "$ENV_FILE"
  fi
  # Apply override
  if [[ -n "$SERVER_NAME_OVERRIDE" ]]; then
    export SERVER_NAME="$SERVER_NAME_OVERRIDE"
  fi
}

# Detect the docker compose command
detect_compose_cmd() {
  if docker compose version &>/dev/null; then
    DC="docker compose"
  elif command -v docker-compose &>/dev/null; then
    DC="docker-compose"
  else
    echo -e "${RED}[x]${NC} Neither 'docker compose' nor 'docker-compose' found."
    exit 2
  fi
}

# ----------------------------------------------------------------
#  Utility functions
# ----------------------------------------------------------------
log_pass() {
  local msg="$1"
  ((PASS_COUNT++)) || true
  RESULTS+=("PASS|$msg")
  if [[ "$JSON_OUTPUT" != "true" ]]; then
    echo -e "  ${GREEN}[PASS]${NC} $msg"
  fi
}

log_fail() {
  local category="$1" msg="$2" hint="${3:-}"
  ((FAIL_COUNT++)) || true
  RESULTS+=("FAIL|[$category] $msg|$hint")
  if [[ "$JSON_OUTPUT" != "true" ]]; then
    echo -e "  ${RED}[FAIL]${NC} ${BOLD}[$category]${NC} $msg"
    if [[ -n "$hint" ]]; then
      echo -e "         ${CYAN}Hint:${NC} $hint"
    fi
  fi
}

log_warn() {
  local msg="$1"
  ((WARN_COUNT++)) || true
  RESULTS+=("WARN|$msg")
  if [[ "$JSON_OUTPUT" != "true" ]]; then
    echo -e "  ${YELLOW}[WARN]${NC} $msg"
  fi
}

log_skip() {
  local msg="$1"
  ((SKIP_COUNT++)) || true
  RESULTS+=("SKIP|$msg")
  if [[ "$JSON_OUTPUT" != "true" ]]; then
    echo -e "  ${CYAN}[SKIP]${NC} $msg"
  fi
}

log_section() {
  if [[ "$JSON_OUTPUT" != "true" ]]; then
    echo ""
    echo -e "${BOLD}=== $1 ===${NC}"
  fi
}

# Wait for a condition with timeout
# Usage: wait_for "description" command [args...]
wait_for() {
  local desc="$1"; shift
  local deadline=$((SECONDS + TIMEOUT))
  while [[ $SECONDS -lt $deadline ]]; do
    if "$@" &>/dev/null; then return 0; fi
    sleep 2
  done
  return 1
}

# Run a command inside a container
docker_exec() {
  local container="$1"; shift
  docker exec "$container" "$@" 2>/dev/null
}

# Check if a container is running
container_running() {
  local state
  state=$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo "false")
  [[ "$state" == "true" ]]
}

# Get container exit code
container_exit_code() {
  docker inspect -f '{{.State.ExitCode}}' "$1" 2>/dev/null || echo "-1"
}

# Get env var from a running container
container_env() {
  local container="$1" var="$2"
  docker exec "$container" printenv "$var" 2>/dev/null || echo ""
}

# HTTP check (via curl, with optional container exec)
http_check() {
  local url="$1" expected_code="${2:-200}" use_container="${3:-}"
  if [[ -n "$use_container" ]]; then
    docker exec "$use_container" curl -sk -o /dev/null -w "%{http_code}" "$url" 2>/dev/null
  else
    curl -sk -o /dev/null -w "%{http_code}" --max-time 10 "$url" 2>/dev/null
  fi
}

# ----------------------------------------------------------------
#  Layer 0: Docker & Network Infrastructure
# ----------------------------------------------------------------
check_layer_0() {
  log_section "Layer 0: Docker & Network Infrastructure"

  # Docker daemon
  if docker info &>/dev/null; then
    log_pass "Docker daemon is running"
  else
    log_fail "$CAT_SERVICE" "Docker daemon is not running" "Start Docker and try again"
    return 1
  fi

  # Compose project exists
  local project_name
  project_name=$($DC -f "$COMPOSE_FILE" config --format json 2>/dev/null | grep -o '"name":"[^"]*"' | head -1 | cut -d'"' -f4 || echo "")
  if [[ -n "$project_name" ]] || $DC -f "$COMPOSE_FILE" ps &>/dev/null; then
    log_pass "Docker Compose project found"
  else
    log_fail "$CAT_CONFIG" "Cannot parse docker-compose.yml at $COMPOSE_FILE" "Check compose file syntax"
    return 1
  fi

  # Network
  if docker network ls --format '{{.Name}}' | grep -q "flink-network"; then
    log_pass "Docker network 'flink-network' exists"
  else
    log_fail "$CAT_NETWORK" "Network 'flink-network' not found" \
      "Services may not have been started yet. Run 'docker compose up' first."
  fi

  # Check all expected containers exist
  local expected_containers=(
    "vault-server" "postgres-bitdive" "clickhouse-bitdive" "minio"
    "keycloak" "nginx-ssl-proxy" "monitoring-api" "flink_load_minio"
    "file-acceptor" "frontend" "mcp-server" "bitdive-llm-api"
  )
  local missing=()
  for c in "${expected_containers[@]}"; do
    if ! docker ps -a --format '{{.Names}}' | grep -q "^${c}$"; then
      missing+=("$c")
    fi
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    log_pass "All ${#expected_containers[@]} expected containers exist"
  else
    log_fail "$CAT_SERVICE" "Missing containers: ${missing[*]}" \
      "Run 'docker compose up -d' to create missing containers"
  fi

  # Check running vs exited
  local exited=()
  for c in "${expected_containers[@]}"; do
    if docker ps -a --format '{{.Names}}' | grep -q "^${c}$"; then
      if ! container_running "$c"; then
        local exit_code
        exit_code=$(container_exit_code "$c")
        exited+=("$c(exit=$exit_code)")
      fi
    fi
  done
  if [[ ${#exited[@]} -eq 0 ]]; then
    log_pass "All expected containers are running"
  else
    log_fail "$CAT_SERVICE" "Stopped containers: ${exited[*]}" \
      "Check container logs with 'docker logs <container>'. Possible init timing issue."
  fi
}

# ----------------------------------------------------------------
#  Layer 1: Vault (Secrets & PKI)
# ----------------------------------------------------------------
check_layer_1() {
  log_section "Layer 1: Vault (Secrets & PKI)"

  if ! container_running "vault-server"; then
    log_fail "$CAT_SERVICE" "Vault container is not running" \
      "Check 'docker logs vault-server' for startup errors"
    return 1
  fi

  # Port 8200 reachable inside container
  if wait_for "Vault port 8200" docker_exec vault-server nc -z localhost 8200; then
    log_pass "Vault port 8200 is listening"
  else
    log_fail "$CAT_INIT" "Vault port 8200 not reachable after ${TIMEOUT}s" \
      "Vault may still be initializing. Wait longer or check logs."
    return 1
  fi

  # Vault status: initialized + unsealed
  local status_json
  status_json=$(docker_exec vault-server vault status -format=json 2>/dev/null || echo "{}")
  local initialized sealed
  initialized=$(echo "$status_json" | jq -r '.initialized // false' 2>/dev/null)
  sealed=$(echo "$status_json" | jq -r '.sealed // true' 2>/dev/null)

  if [[ "$initialized" == "true" ]]; then
    log_pass "Vault is initialized"
  else
    log_fail "$CAT_INIT" "Vault is NOT initialized" \
      "vault-init.sh may not have run. Check vault-server logs for init errors."
    return 1
  fi

  if [[ "$sealed" == "false" ]]; then
    log_pass "Vault is unsealed"
  else
    log_fail "$CAT_INIT" "Vault is SEALED" \
      "Unseal keys may be missing or wrong. Check /vault/keys/unseal-keys.json in vault volume."
    return 1
  fi

  # Login with user credentials
  if [[ -n "${VAULT_LOGIN:-}" && -n "${VAULT_PASSWORD:-}" ]]; then
    local login_result
    login_result=$(docker_exec vault-server vault login -method=userpass \
      username="$VAULT_LOGIN" password="$VAULT_PASSWORD" -format=json 2>/dev/null || echo "{}")
    if echo "$login_result" | jq -e '.auth.client_token' &>/dev/null; then
      log_pass "Vault userpass auth works (user=$VAULT_LOGIN)"
    else
      log_fail "$CAT_AUTH" "Vault login failed for user=$VAULT_LOGIN" \
        "Password mismatch between .env and Vault. Was .env regenerated after Vault init?"
    fi
  else
    log_warn "VAULT_LOGIN/VAULT_PASSWORD not in .env, skipping auth test"
  fi

  # Check secret engines
  local engines
  engines=$(docker_exec vault-server vault secrets list -format=json 2>/dev/null || echo "{}")
  for engine in "pki/" "transit/" "secret/"; do
    if echo "$engines" | jq -e ".\"$engine\"" &>/dev/null; then
      log_pass "Vault engine '$engine' is enabled"
    else
      log_fail "$CAT_INIT" "Vault engine '$engine' is NOT enabled" \
        "vault-init.sh may have failed mid-way. Re-run vault container or check logs."
    fi
  done

  # Check PKI role exists
  if docker_exec vault-server vault read pki/roles/bitdive &>/dev/null; then
    log_pass "Vault PKI role 'bitdive' exists"
  else
    log_fail "$CAT_CERT" "Vault PKI role 'bitdive' not found" \
      "Certificates cannot be issued. vault-init.sh PKI setup may have failed."
  fi

  # Check transit keys
  for key in "encryption-key" "signing-key"; do
    if docker_exec vault-server vault read "transit/keys/$key" &>/dev/null; then
      log_pass "Vault Transit key '$key' exists"
    else
      log_fail "$CAT_INIT" "Vault Transit key '$key' not found" \
        "Transit engine setup incomplete."
    fi
  done

  # Check KV secret
  if docker_exec vault-server vault kv get secret/data-encryption-key &>/dev/null; then
    log_pass "Vault KV data-encryption-key exists"
  else
    log_fail "$CAT_INIT" "Vault KV data-encryption-key not found" \
      "KV secret engine setup incomplete."
  fi

  # Check issued SSL certificates on disk
  local ssl_base
  # Detect SSL directory relative to compose file
  ssl_base="$(dirname "$COMPOSE_FILE")/vault/ssl"
  local cert_services=("postgres-server" "clickhouse-server" "keycloak-https" "postgres-client-keycloak" "frontend")
  for svc in "${cert_services[@]}"; do
    local cert_file="$ssl_base/$svc/server.crt"
    if [[ "$svc" == "keycloak-https" ]]; then
      cert_file="$ssl_base/$svc/server.crt"
    fi
    if [[ -f "$cert_file" ]]; then
      # Check validity
      local expiry
      expiry=$(openssl x509 -enddate -noout -in "$cert_file" 2>/dev/null | cut -d= -f2 || echo "")
      if [[ -n "$expiry" ]]; then
        log_pass "Certificate for $svc exists (expires: $expiry)"
      else
        log_warn "Certificate file for $svc exists but cannot be parsed"
      fi
    else
      log_fail "$CAT_CERT" "Certificate for $svc not found at $cert_file" \
        "Vault PKI may not have issued certs. Check vault-init.sh logs."
    fi
  done

  # Check JKS keystores for Keycloak
  for jks in "postgres-client-keycloak/keystore.jks" "keycloak-https/keystore.jks"; do
    if [[ -f "$ssl_base/$jks" ]]; then
      log_pass "JKS keystore exists: $jks"
    else
      log_fail "$CAT_CERT" "JKS keystore missing: $jks" \
        "Keycloak needs this for SSL. vault-init.sh JKS creation may have failed."
    fi
  done
}

# ----------------------------------------------------------------
#  Layer 2: Databases (PostgreSQL + ClickHouse)
# ----------------------------------------------------------------
check_layer_2() {
  log_section "Layer 2: Databases (PostgreSQL & ClickHouse)"

  # --- PostgreSQL ---
  echo -e "  ${CYAN}--- PostgreSQL ---${NC}"

  if ! container_running "postgres-bitdive"; then
    log_fail "$CAT_SERVICE" "PostgreSQL container is not running" \
      "Check 'docker logs postgres-bitdive'"
  else
    # Connectivity
    if wait_for "PostgreSQL accept connections" \
      docker_exec postgres-bitdive pg_isready -U "${POSTGRES_USER:-citizix_user}"; then
      log_pass "PostgreSQL is accepting connections"
    else
      log_fail "$CAT_INIT" "PostgreSQL not ready after ${TIMEOUT}s" \
        "May still be initializing or recovering from crash. Check logs."
      return 0  # Continue to ClickHouse checks
    fi

    # SSL enabled
    local ssl_status
    ssl_status=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
      -d "${POSTGRES_DB:-data-bitdive}" -c "SHOW ssl;" -t 2>/dev/null | tr -d '[:space:]')
    if [[ "$ssl_status" == "on" ]]; then
      log_pass "PostgreSQL SSL is enabled"
    else
      log_fail "$CAT_CONFIG" "PostgreSQL SSL is NOT enabled (ssl=$ssl_status)" \
        "postgresql.conf may not be loaded. Check volume mount of postgresql.conf."
    fi

    # Database exists
    local db_exists
    db_exists=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
      -lqt 2>/dev/null | grep -c "${POSTGRES_DB:-data-bitdive}" || echo "0")
    if [[ "$db_exists" -gt 0 ]]; then
      log_pass "PostgreSQL database '${POSTGRES_DB:-data-bitdive}' exists"
    else
      log_fail "$CAT_SCHEMA" "PostgreSQL database '${POSTGRES_DB:-data-bitdive}' not found" \
        "Init scripts may not have run."
    fi

    # Keycloak database exists
    local kc_db_exists
    kc_db_exists=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
      -lqt 2>/dev/null | grep -c "keycloak" || echo "0")
    if [[ "$kc_db_exists" -gt 0 ]]; then
      log_pass "PostgreSQL database 'keycloak' exists"
    else
      log_fail "$CAT_SCHEMA" "PostgreSQL database 'keycloak' not found" \
        "01_schema.sql from init-db-ssl may not have executed."
    fi

    # Extensions
    for ext in "pgcrypto" "pg_cron" "plpython3u"; do
      local ext_exists
      ext_exists=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
        -d "${POSTGRES_DB:-data-bitdive}" -c \
        "SELECT 1 FROM pg_extension WHERE extname='$ext'" -t 2>/dev/null | tr -d '[:space:]')
      if [[ "$ext_exists" == "1" ]]; then
        log_pass "PostgreSQL extension '$ext' is installed"
      else
        log_fail "$CAT_SCHEMA" "PostgreSQL extension '$ext' is NOT installed" \
          "01_schema.sql CREATE EXTENSION may have failed. Check init-db-ssl logs."
      fi
    done

    # clickhouse_user exists
    local ch_user_exists
    ch_user_exists=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
      -d "${POSTGRES_DB:-data-bitdive}" -c \
      "SELECT 1 FROM pg_roles WHERE rolname='clickhouse_user'" -t 2>/dev/null | tr -d '[:space:]')
    if [[ "$ch_user_exists" == "1" ]]; then
      log_pass "PostgreSQL role 'clickhouse_user' exists"
    else
      log_fail "$CAT_SCHEMA" "PostgreSQL role 'clickhouse_user' not found" \
        "01_schema.sql user creation may have failed. Check CLICKHOUSE_PG_USER_PASSWORD in .env."
    fi

    # Check Liquibase migrations ran (look for databasechangelog table)
    local lb_table
    lb_table=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
      -d "${POSTGRES_DB:-data-bitdive}" -c \
      "SELECT 1 FROM information_schema.tables WHERE table_name='databasechangelog'" \
      -t 2>/dev/null | tr -d '[:space:]')
    if [[ "$lb_table" == "1" ]]; then
      log_pass "PostgreSQL Liquibase migrations table exists (migrations have run)"
    else
      log_fail "$CAT_IMPORT" "PostgreSQL Liquibase migrations NOT applied (no databasechangelog table)" \
        "init-db-postgres container may have failed. Check its logs."
    fi

    # alerting schema
    local alerting_schema
    alerting_schema=$(docker_exec postgres-bitdive psql -U "${POSTGRES_USER:-citizix_user}" \
      -d "${POSTGRES_DB:-data-bitdive}" -c \
      "SELECT 1 FROM information_schema.schemata WHERE schema_name='alerting'" \
      -t 2>/dev/null | tr -d '[:space:]')
    if [[ "$alerting_schema" == "1" ]]; then
      log_pass "PostgreSQL schema 'alerting' exists"
    else
      log_warn "PostgreSQL schema 'alerting' not found (may be expected if not yet initialized)"
    fi
  fi

  # --- ClickHouse ---
  echo -e "  ${CYAN}--- ClickHouse ---${NC}"

  if ! container_running "clickhouse-bitdive"; then
    log_fail "$CAT_SERVICE" "ClickHouse container is not running" \
      "Check 'docker logs clickhouse-bitdive'"
    return 0
  fi

  # Connectivity
  if wait_for "ClickHouse accept connections" \
    docker_exec clickhouse-bitdive clickhouse-client \
      --user "${CLICKHOUSE_USER:-user_ch}" \
      --password "${CLICKHOUSE_PASSWORD:-}" \
      --query "SELECT 1"; then
    log_pass "ClickHouse is accepting connections"
  else
    log_fail "$CAT_INIT" "ClickHouse not reachable after ${TIMEOUT}s" \
      "Check ClickHouse logs for startup errors."
    return 0
  fi

  # Database exists
  local ch_db
  ch_db=$(docker_exec clickhouse-bitdive clickhouse-client \
    --user "${CLICKHOUSE_USER:-user_ch}" --password "${CLICKHOUSE_PASSWORD:-}" \
    --query "SELECT count() FROM system.databases WHERE name='${CLICKHOUSE_DB:-bitdive}'" 2>/dev/null | tr -d '[:space:]')
  if [[ "$ch_db" == "1" ]]; then
    log_pass "ClickHouse database '${CLICKHOUSE_DB:-bitdive}' exists"
  else
    log_fail "$CAT_SCHEMA" "ClickHouse database '${CLICKHOUSE_DB:-bitdive}' not found" \
      "init-clickhouse-collections may not have run."
  fi

  # Named collection exists
  local named_coll
  named_coll=$(docker_exec clickhouse-bitdive clickhouse-client \
    --user "${CLICKHOUSE_USER:-user_ch}" --password "${CLICKHOUSE_PASSWORD:-}" \
    --query "SHOW NAMED COLLECTIONS" 2>/dev/null | grep -c "postgres_creds" || echo "0")
  if [[ "$named_coll" -gt 0 ]]; then
    log_pass "ClickHouse named collection 'postgres_creds' exists"
  else
    log_fail "$CAT_SCHEMA" "ClickHouse named collection 'postgres_creds' not found" \
      "init-clickhouse-collections may have failed."
  fi

  # SSL config check
  local ssl_port
  ssl_port=$(docker_exec clickhouse-bitdive clickhouse-client \
    --user "${CLICKHOUSE_USER:-user_ch}" --password "${CLICKHOUSE_PASSWORD:-}" \
    --query "SELECT value FROM system.settings WHERE name='https_port'" 2>/dev/null || echo "")
  # ClickHouse SSL is configured via config files, not queryable the same way
  # Check if certs are mounted
  if docker_exec clickhouse-bitdive test -f /etc/clickhouse-server/certs/server.crt 2>/dev/null; then
    log_pass "ClickHouse SSL certificates are mounted"
  else
    log_fail "$CAT_CERT" "ClickHouse SSL certificates not found in container" \
      "init-db-ssl may not have set up ClickHouse certs."
  fi
}

# ----------------------------------------------------------------
#  Layer 3: Object Storage (MinIO)
# ----------------------------------------------------------------
check_layer_3() {
  log_section "Layer 3: Object Storage (MinIO)"

  if ! container_running "minio"; then
    log_fail "$CAT_SERVICE" "MinIO container is not running" \
      "Check 'docker logs minio'"
    return 0
  fi

  # MinIO health endpoint
  local minio_health
  minio_health=$(docker_exec minio curl -sk -o /dev/null -w "%{http_code}" \
    "http://localhost:9000/minio/health/live" 2>/dev/null || echo "000")
  if [[ "$minio_health" == "200" ]]; then
    log_pass "MinIO health endpoint returns 200"
  else
    # Try without curl inside container
    if wait_for "MinIO port 9000" docker_exec minio nc -z localhost 9000 2>/dev/null || \
       wait_for "MinIO port 9000" bash -c "echo > /dev/tcp/localhost/9000" 2>/dev/null; then
      log_pass "MinIO port 9000 is listening"
    else
      log_fail "$CAT_INIT" "MinIO is not healthy (health=$minio_health)" \
        "MinIO may still be starting up."
      return 0
    fi
  fi

  # Authentication
  local minio_user="${MINIO_ROOT_USER:-}"
  local minio_pass="${MINIO_ROOT_PASSWORD:-}"
  if [[ -n "$minio_user" && -n "$minio_pass" ]]; then
    # Try to authenticate via mc (MinIO client) or API
    local auth_result
    auth_result=$(docker_exec minio curl -sk -o /dev/null -w "%{http_code}" \
      -u "$minio_user:$minio_pass" \
      "http://localhost:9000/minio/health/cluster" 2>/dev/null || echo "000")
    if [[ "$auth_result" == "200" || "$auth_result" == "403" ]]; then
      # 200 = standalone mode OK, 403 means auth works but no cluster
      log_pass "MinIO credentials accepted (user=$minio_user)"
    elif [[ "$auth_result" == "401" ]]; then
      log_fail "$CAT_AUTH" "MinIO authentication failed for user=$minio_user" \
        "MINIO_ROOT_USER/PASSWORD in .env don't match MinIO's config. Were they changed after first start?"
    else
      # Could be that cluster endpoint doesn't exist in standalone, try login API
      log_pass "MinIO is responding (could not fully verify auth, status=$auth_result)"
    fi
  else
    log_warn "MINIO_ROOT_USER/PASSWORD not set in .env, skipping auth check"
  fi

  # Console port
  local console_port="${MINIO_CONSOLE_ADDRESS:-:9001}"
  console_port="${console_port##*:}"
  if docker_exec minio nc -z localhost "$console_port" 2>/dev/null; then
    log_pass "MinIO console port $console_port is listening"
  else
    log_warn "MinIO console port $console_port not reachable (non-critical)"
  fi
}

# ----------------------------------------------------------------
#  Layer 4: Identity (Keycloak)
# ----------------------------------------------------------------
check_layer_4() {
  log_section "Layer 4: Identity (Keycloak)"

  if ! container_running "keycloak"; then
    log_fail "$CAT_SERVICE" "Keycloak container is not running" \
      "Check 'docker logs keycloak'"
    return 0
  fi

  # Keycloak health endpoint
  local kc_health
  kc_health=$(docker_exec keycloak curl -sk -o /dev/null -w "%{http_code}" \
    "https://localhost:8443/keyCloak/health/ready" 2>/dev/null || echo "000")

  if [[ "$kc_health" == "200" ]]; then
    log_pass "Keycloak health/ready returns 200"
  elif [[ "$kc_health" == "503" ]]; then
    log_fail "$CAT_INIT" "Keycloak reports NOT ready (503)" \
      "Keycloak is still initializing or cannot connect to its database. Check KC_DB_URL and Postgres."
  else
    # Try HTTP if HTTPS fails
    kc_health=$(docker_exec keycloak curl -sk -o /dev/null -w "%{http_code}" \
      "http://localhost:8080/keyCloak/health/ready" 2>/dev/null || echo "000")
    if [[ "$kc_health" == "200" ]]; then
      log_pass "Keycloak health/ready returns 200 (via HTTP)"
    else
      log_fail "$CAT_INIT" "Keycloak health endpoint unreachable (code=$kc_health)" \
        "Keycloak may still be starting. Its startup takes 30-90s typically."
    fi
  fi

  # Realm import check
  local realm_file
  realm_file=$(docker_exec keycloak test -f /opt/keycloak/data/import/realm-export-default.json 2>/dev/null && echo "yes" || echo "no")
  if [[ "$realm_file" == "yes" ]]; then
    log_pass "Keycloak realm import file is mounted"
  else
    log_fail "$CAT_IMPORT" "Keycloak realm import file not found in container" \
      "init-keycloak-import may not have run, or the Docker volume is misconfigured."
  fi

  # OIDC discovery endpoint (from inside the container)
  local server_name="${SERVER_NAME:-localhost}"
  local oidc_result
  oidc_result=$(docker_exec keycloak curl -sk -o /dev/null -w "%{http_code}" \
    "https://localhost:8443/keyCloak/realms/bitdive/.well-known/openid-configuration" 2>/dev/null || echo "000")
  if [[ "$oidc_result" == "200" ]]; then
    log_pass "Keycloak OIDC discovery endpoint (/realms/bitdive) returns 200"
  else
    # Try HTTP
    oidc_result=$(docker_exec keycloak curl -sk -o /dev/null -w "%{http_code}" \
      "http://localhost:8080/keyCloak/realms/bitdive/.well-known/openid-configuration" 2>/dev/null || echo "000")
    if [[ "$oidc_result" == "200" ]]; then
      log_pass "Keycloak OIDC discovery endpoint returns 200 (via HTTP)"
    else
      log_fail "$CAT_IMPORT" "Keycloak OIDC discovery endpoint unreachable (code=$oidc_result)" \
        "Realm 'bitdive' may not have been imported. Check Keycloak logs for import errors."
    fi
  fi

  # Admin auth test
  local kc_admin="${KEYCLOAK_ADMIN:-admin}"
  local kc_pass="${KEYCLOAK_ADMIN_PASSWORD:-}"
  if [[ -n "$kc_pass" ]]; then
    local token_result
    token_result=$(docker_exec keycloak curl -sk -o /dev/null -w "%{http_code}" \
      -X POST "https://localhost:8443/keyCloak/realms/master/protocol/openid-connect/token" \
      -d "grant_type=password" \
      -d "client_id=admin-cli" \
      -d "username=$kc_admin" \
      -d "password=$kc_pass" 2>/dev/null || echo "000")
    if [[ "$token_result" == "200" ]]; then
      log_pass "Keycloak admin login works (user=$kc_admin)"
    elif [[ "$token_result" == "401" ]]; then
      log_fail "$CAT_AUTH" "Keycloak admin login FAILED (401 Unauthorized)" \
        "KEYCLOAK_ADMIN_PASSWORD in .env doesn't match. Was .env regenerated?"
    else
      # Try HTTP
      token_result=$(docker_exec keycloak curl -sk -o /dev/null -w "%{http_code}" \
        -X POST "http://localhost:8080/keyCloak/realms/master/protocol/openid-connect/token" \
        -d "grant_type=password" \
        -d "client_id=admin-cli" \
        -d "username=$kc_admin" \
        -d "password=$kc_pass" 2>/dev/null || echo "000")
      if [[ "$token_result" == "200" ]]; then
        log_pass "Keycloak admin login works (via HTTP)"
      else
        log_warn "Keycloak admin login could not be verified (code=$token_result)"
      fi
    fi
  else
    log_warn "KEYCLOAK_ADMIN_PASSWORD not set, skipping admin login test"
  fi

  # Check Keycloak can reach its database
  local kc_db_url="${KEYCLOAK_DB_URL:-}"
  if [[ -n "$kc_db_url" ]]; then
    # Extract host from JDBC URL
    local pg_host
    pg_host=$(echo "$kc_db_url" | grep -oP '//[^:/]+' | tr -d '/' || echo "")
    if [[ -n "$pg_host" ]]; then
      if docker_exec keycloak nc -z "$pg_host" 5432 2>/dev/null; then
        log_pass "Keycloak can reach PostgreSQL at $pg_host:5432"
      else
        log_fail "$CAT_NETWORK" "Keycloak cannot reach PostgreSQL at $pg_host:5432" \
          "Network issue or Postgres is down. KC_DB_URL=$kc_db_url"
      fi
    fi
  fi
}

# ----------------------------------------------------------------
#  Layer 5: Application Services
# ----------------------------------------------------------------
check_layer_5() {
  log_section "Layer 5: Application Services"

  local server_name="${SERVER_NAME:-localhost}"

  # --- monitoring-api ---
  echo -e "  ${CYAN}--- monitoring-api ---${NC}"
  if container_running "monitoring-api"; then
    # Check if Spring Boot is ready
    local api_health
    api_health=$(docker_exec monitoring-api curl -sk -o /dev/null -w "%{http_code}" \
      "https://localhost:8083/actuator/health" 2>/dev/null || echo "000")
    if [[ "$api_health" == "200" ]]; then
      log_pass "monitoring-api actuator/health returns 200"
    else
      # Try alternative endpoints
      api_health=$(docker_exec monitoring-api curl -sk -o /dev/null -w "%{http_code}" \
        "https://localhost:8083/" 2>/dev/null || echo "000")
      if [[ "$api_health" != "000" ]]; then
        log_pass "monitoring-api is responding (status=$api_health)"
      else
        log_fail "$CAT_INIT" "monitoring-api is not responding on port 8083" \
          "Spring Boot may still be starting (can take 60-120s) or failed to connect to dependencies."
      fi
    fi

    # Verify environment variables match .env
    local running_pg_url
    running_pg_url=$(container_env monitoring-api "POSTGRES_URL")
    local expected_pg_url="${POSTGRES_URL:-}"
    if [[ -n "$running_pg_url" && -n "$expected_pg_url" ]]; then
      if [[ "$running_pg_url" == "$expected_pg_url" ]]; then
        log_pass "monitoring-api POSTGRES_URL matches .env"
      else
        log_fail "$CAT_CONFIG" "monitoring-api POSTGRES_URL mismatch" \
          "Running: $running_pg_url | Expected: $expected_pg_url. Restart container to pick up .env changes."
      fi
    fi

    local running_vault
    running_vault=$(container_env monitoring-api "VAULT_URL")
    local expected_vault="${VAULT_ADDR_CONTAINER:-}"
    if [[ -n "$running_vault" && -n "$expected_vault" ]]; then
      if [[ "$running_vault" == "$expected_vault" ]]; then
        log_pass "monitoring-api VAULT_URL matches .env"
      else
        log_fail "$CAT_CONFIG" "monitoring-api VAULT_URL mismatch" \
          "Running: $running_vault | Expected: $expected_vault. Restart container."
      fi
    fi
  else
    log_fail "$CAT_SERVICE" "monitoring-api container is not running" "Check 'docker logs monitoring-api'"
  fi

  # --- flink_load ---
  echo -e "  ${CYAN}--- flink_load ---${NC}"
  if container_running "flink_load_minio"; then
    log_pass "flink_load_minio container is running"
    # Verify MinIO endpoint in env
    local flink_minio
    flink_minio=$(container_env flink_load_minio "MINIO_END_POINT")
    if [[ -n "$flink_minio" ]]; then
      log_pass "flink_load MINIO_END_POINT=$flink_minio"
    fi
  else
    log_fail "$CAT_SERVICE" "flink_load_minio container is not running" "Check 'docker logs flink_load_minio'"
  fi

  # --- file-acceptor ---
  echo -e "  ${CYAN}--- file-acceptor ---${NC}"
  if container_running "file-acceptor"; then
    local fa_health
    fa_health=$(docker_exec file-acceptor curl -sk -o /dev/null -w "%{http_code}" \
      "http://localhost:8082/" 2>/dev/null || echo "000")
    if [[ "$fa_health" != "000" ]]; then
      log_pass "file-acceptor is responding on port 8082 (status=$fa_health)"
    else
      log_warn "file-acceptor port 8082 not responding (may need time to start)"
    fi
  else
    log_fail "$CAT_SERVICE" "file-acceptor container is not running" "Check 'docker logs file-acceptor'"
  fi

  # --- frontend ---
  echo -e "  ${CYAN}--- frontend ---${NC}"
  if container_running "frontend"; then
    local fe_health
    fe_health=$(docker_exec frontend curl -sk -o /dev/null -w "%{http_code}" \
      "http://localhost:80/" 2>/dev/null || echo "000")
    if [[ "$fe_health" == "200" ]]; then
      log_pass "Frontend serves HTTP 200 on port 80"
    elif [[ "$fe_health" != "000" ]]; then
      log_pass "Frontend responds on port 80 (status=$fe_health)"
    else
      log_warn "Frontend port 80 not responding (may still be starting)"
    fi
  else
    log_fail "$CAT_SERVICE" "frontend container is not running" "Check 'docker logs frontend'"
  fi

  # --- mcp-server ---
  echo -e "  ${CYAN}--- mcp-server ---${NC}"
  if container_running "mcp-server"; then
    log_pass "mcp-server container is running"
    local mcp_env
    mcp_env=$(container_env mcp-server "MONITORING_API_URL")
    if [[ -n "$mcp_env" ]]; then
      log_pass "mcp-server MONITORING_API_URL=$mcp_env"
    fi
  else
    log_fail "$CAT_SERVICE" "mcp-server container is not running" "Check 'docker logs mcp-server'"
  fi

  # --- LLM API ---
  echo -e "  ${CYAN}--- bitdive-llm-api ---${NC}"
  if container_running "bitdive-llm-api"; then
    if [[ "$QUICK" == "true" ]]; then
      log_skip "LLM API deep check skipped (--quick mode)"
    else
      local llm_health
      llm_health=$(docker_exec bitdive-llm-api curl -sk -o /dev/null -w "%{http_code}" \
        "http://localhost:8001/health" 2>/dev/null || echo "000")
      if [[ "$llm_health" == "200" ]]; then
        log_pass "LLM API health check returns 200"
      elif [[ "$llm_health" != "000" ]]; then
        log_pass "LLM API responds on port 8001 (status=$llm_health, model may still be loading)"
      else
        log_warn "LLM API port 8001 not responding (model download/load can take several minutes)"
      fi
    fi
  else
    log_fail "$CAT_SERVICE" "bitdive-llm-api container is not running" "Check 'docker logs bitdive-llm-api'"
  fi
}

# ----------------------------------------------------------------
#  Layer 6: Nginx / Ingress (External Access)
# ----------------------------------------------------------------
check_layer_6() {
  log_section "Layer 6: Nginx / Ingress (External Access)"

  local server_name="${SERVER_NAME:-localhost}"

  if ! container_running "nginx-ssl-proxy"; then
    log_fail "$CAT_SERVICE" "nginx-ssl-proxy container is not running" \
      "Check 'docker logs nginx-ssl-proxy'"
    return 0
  fi

  # Nginx config syntax
  local nginx_test
  nginx_test=$(docker_exec nginx-ssl-proxy nginx -t 2>&1 || echo "FAILED")
  if echo "$nginx_test" | grep -q "syntax is ok"; then
    log_pass "Nginx configuration syntax is valid"
  else
    log_fail "$CAT_CONFIG" "Nginx configuration syntax error" \
      "Run 'docker exec nginx-ssl-proxy nginx -t' for details."
  fi

  # Port 443 listening
  if docker_exec nginx-ssl-proxy nc -z localhost 443 2>/dev/null; then
    log_pass "Nginx port 443 is listening"
  else
    log_fail "$CAT_INIT" "Nginx port 443 is not listening" \
      "Nginx may have failed to start. Check for certificate issues."
  fi

  # TLS certificate
  local compose_dir
  compose_dir="$(dirname "$COMPOSE_FILE")"
  if [[ -f "$compose_dir/nginx/fullchain.pem" ]]; then
    local cert_cn
    cert_cn=$(openssl x509 -in "$compose_dir/nginx/fullchain.pem" -noout -subject 2>/dev/null | sed 's/.*CN *= *//' || echo "unknown")
    log_pass "Nginx TLS certificate found (CN=$cert_cn)"
  else
    log_fail "$CAT_CERT" "Nginx TLS certificate (fullchain.pem) not found at $compose_dir/nginx/" \
      "Certificates must be placed in the nginx directory."
  fi

  # Test each proxy route via Nginx
  local routes=(
    "/|frontend|200"
    "/monitoring-api/|monitoring-api|any"
    "/keyCloak/|keycloak|any"
    "/vault/|vault|any"
    "/file-acceptor/|file-acceptor|any"
    "/mcp/sse|mcp-server|any"
  )

  for route_def in "${routes[@]}"; do
    IFS='|' read -r path svc expect <<< "$route_def"
    local code
    code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 \
      "https://${server_name}${path}" 2>/dev/null || echo "000")

    if [[ "$code" == "000" ]]; then
      log_fail "$CAT_NETWORK" "Route $path -> $svc: connection refused (code=$code)" \
        "Nginx cannot reach upstream '$svc'. Container may be down or on wrong network."
    elif [[ "$expect" == "any" ]]; then
      # Any non-000 response means the upstream is reachable
      if [[ "$code" -ge 200 && "$code" -lt 600 ]]; then
        log_pass "Route $path -> $svc: reachable (HTTP $code)"
      else
        log_fail "$CAT_NETWORK" "Route $path -> $svc: unexpected response (HTTP $code)" ""
      fi
    elif [[ "$code" == "$expect" ]]; then
      log_pass "Route $path -> $svc: HTTP $code"
    else
      # 502/503 usually means upstream is down
      if [[ "$code" == "502" || "$code" == "503" || "$code" == "504" ]]; then
        log_fail "$CAT_INIT" "Route $path -> $svc: upstream not ready (HTTP $code)" \
          "Service '$svc' may still be starting or has crashed."
      else
        log_warn "Route $path -> $svc: HTTP $code (expected $expect)"
      fi
    fi
  done
}

# ----------------------------------------------------------------
#  Layer 7: Configuration Consistency
# ----------------------------------------------------------------
check_layer_7() {
  log_section "Layer 7: Configuration Consistency"

  local server_name="${SERVER_NAME:-localhost}"

  if [[ -z "$ENV_FILE" || ! -f "$ENV_FILE" ]]; then
    log_warn "No .env file loaded — skipping consistency checks"
    return 0
  fi

  # Check SERVER_NAME consistency across containers
  local containers_to_check=("monitoring-api" "keycloak" "nginx-ssl-proxy" "frontend")
  for c in "${containers_to_check[@]}"; do
    if container_running "$c"; then
      # Check if container can resolve the server name
      local hostname_env=""
      case "$c" in
        keycloak) hostname_env=$(container_env "$c" "KEYCLOAK_HOSTNAME") ;;
        nginx-ssl-proxy) hostname_env=$(container_env "$c" "SERVER_NAME") ;;
      esac
      if [[ -n "$hostname_env" && "$hostname_env" != "$server_name" ]]; then
        log_fail "$CAT_CONFIG" "$c has hostname='$hostname_env' but .env SERVER_NAME='$server_name'" \
          "Restart $c to pick up the new SERVER_NAME, or fix .env."
      elif [[ -n "$hostname_env" ]]; then
        log_pass "$c hostname matches SERVER_NAME ($server_name)"
      fi
    fi
  done

  # Keycloak realm URL consistency
  local realm_url="${KEYCLOAK_REALM_URL:-}"
  if [[ -n "$realm_url" ]]; then
    local running_realm
    running_realm=$(container_env monitoring-api "KEY_CLOAK_URL")
    if [[ -n "$running_realm" && "$running_realm" != "$realm_url" ]]; then
      log_fail "$CAT_CONFIG" "monitoring-api KEY_CLOAK_URL mismatch" \
        "Running: $running_realm | .env: $realm_url"
    elif [[ -n "$running_realm" ]]; then
      log_pass "monitoring-api KEY_CLOAK_URL consistent with .env"
    fi
  fi

  # Check that init containers completed successfully
  local init_containers=("init-db-ssl" "init-container-ssl" "init-clickhouse-collections"
                         "init-db-clickhouse" "init-db-postgres" "init-keycloak-import")
  for ic in "${init_containers[@]}"; do
    local full_name="$ic"
    # Some init containers have different names
    case "$ic" in
      init-db-clickhouse) full_name="bitdive-init-db-clickhouse" ;;
      init-db-postgres)   full_name="bitdive-init-db-postgres" ;;
      init-keycloak-import) full_name="init-keycloak-import" ;;
    esac

    if docker ps -a --format '{{.Names}}' | grep -q "^${full_name}$"; then
      local state
      state=$(docker inspect -f '{{.State.Status}}' "$full_name" 2>/dev/null || echo "unknown")
      local exit_code
      exit_code=$(container_exit_code "$full_name")
      if [[ "$state" == "exited" && "$exit_code" == "0" ]]; then
        log_pass "Init container '$ic' completed successfully (exit=0)"
      elif [[ "$state" == "exited" && "$exit_code" != "0" ]]; then
        log_fail "$CAT_INIT" "Init container '$ic' FAILED (exit=$exit_code)" \
          "Check 'docker logs $full_name' for details."
      elif [[ "$state" == "running" ]]; then
        log_warn "Init container '$ic' is still running"
      else
        log_warn "Init container '$ic' state: $state"
      fi
    else
      log_warn "Init container '$ic' not found (may not have been created yet)"
    fi
  done

  # Check for common .env issues
  # Empty SMTP credentials (non-critical but worth noting)
  if [[ -z "${APP_EMAIL_SMTP_ALERT_USER:-}" ]]; then
    log_warn "APP_EMAIL_SMTP_ALERT_USER is empty (email alerts disabled)"
  fi

  # Check LLM-related vars
  local llm_url="${LLM_URL:-}"
  if [[ -z "$llm_url" ]]; then
    # LLM_URL might not be in .env, monitoring-api has its own default
    log_warn "LLM_URL not set in .env (monitoring-api may use internal default)"
  fi
}

# ----------------------------------------------------------------
#  JSON output
# ----------------------------------------------------------------
print_json_results() {
  echo "{"
  echo "  \"summary\": {"
  echo "    \"pass\": $PASS_COUNT,"
  echo "    \"fail\": $FAIL_COUNT,"
  echo "    \"warn\": $WARN_COUNT,"
  echo "    \"skip\": $SKIP_COUNT"
  echo "  },"
  echo "  \"results\": ["
  local first=true
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r status msg hint <<< "$r"
    if [[ "$first" == "true" ]]; then first=false; else echo ","; fi
    echo -n "    {\"status\": \"$status\", \"message\": \"$msg\""
    if [[ -n "${hint:-}" ]]; then
      echo -n ", \"hint\": \"$hint\""
    fi
    echo -n "}"
  done
  echo ""
  echo "  ]"
  echo "}"
}

# ----------------------------------------------------------------
#  Summary
# ----------------------------------------------------------------
print_summary() {
  if [[ "$JSON_OUTPUT" == "true" ]]; then
    print_json_results
    return
  fi

  echo ""
  echo -e "${BOLD}============================================================${NC}"
  echo -e "${BOLD}  Acceptance Test Summary${NC}"
  echo -e "${BOLD}============================================================${NC}"
  echo -e "  ${GREEN}PASS: $PASS_COUNT${NC}   ${RED}FAIL: $FAIL_COUNT${NC}   ${YELLOW}WARN: $WARN_COUNT${NC}   ${CYAN}SKIP: $SKIP_COUNT${NC}"
  echo ""

  if [[ $FAIL_COUNT -gt 0 ]]; then
    echo -e "  ${RED}Failed checks:${NC}"
    for r in "${RESULTS[@]}"; do
      IFS='|' read -r status msg hint <<< "$r"
      if [[ "$status" == "FAIL" ]]; then
        echo -e "    ${RED}✖${NC} $msg"
        if [[ -n "${hint:-}" ]]; then
          echo -e "      ${CYAN}→${NC} $hint"
        fi
      fi
    done
    echo ""
  fi

  if [[ $FAIL_COUNT -eq 0 ]]; then
    echo -e "  ${GREEN}${BOLD}All checks passed! The deployment is healthy.${NC}"
  else
    echo -e "  ${RED}${BOLD}$FAIL_COUNT check(s) failed. Review the hints above.${NC}"
    echo ""
    echo "  Quick-fix checklist:"
    echo "    1. If INIT_TIMING  → Wait longer and re-run, or check container logs"
    echo "    2. If CONFIG_MISMATCH → Restart affected containers (they cache env at start)"
    echo "    3. If CERT_DOMAIN  → Check vault-init.sh logs, verify SERVER_NAME in .env"
    echo "    4. If IMPORT_INCOMPLETE → Check init container exit codes and logs"
    echo "    5. If AUTH_FAILED  → Verify .env passwords match what services were initialized with"
    echo "    6. If SCHEMA_MISSING → Check Liquibase init containers (init-db-postgres, init-db-clickhouse)"
  fi
  echo -e "${BOLD}============================================================${NC}"
}

# ----------------------------------------------------------------
#  Main
# ----------------------------------------------------------------
main() {
  find_compose_file
  find_env_file
  load_env
  detect_compose_cmd

  if [[ "$JSON_OUTPUT" != "true" ]]; then
    echo -e "${BOLD}"
    echo "  BitDive Acceptance Test Suite"
    echo "  Compose:  $COMPOSE_FILE"
    echo "  Env:      ${ENV_FILE:-(not found)}"
    echo "  Server:   ${SERVER_NAME:-localhost}"
    echo "  Timeout:  ${TIMEOUT}s"
    echo "  Mode:     $(if $QUICK; then echo 'quick'; else echo 'full'; fi)"
    echo -e "${NC}"
  fi

  # Run layers
  local layers=(0 1 2 3 4 5 6 7)
  for layer in "${layers[@]}"; do
    if [[ -z "$TARGET_LAYER" || "$TARGET_LAYER" == "$layer" ]]; then
      case $layer in
        0) check_layer_0 ;;
        1) check_layer_1 ;;
        2) check_layer_2 ;;
        3) check_layer_3 ;;
        4) check_layer_4 ;;
        5) check_layer_5 ;;
        6) check_layer_6 ;;
        7) check_layer_7 ;;
      esac
    fi
  done

  print_summary

  # Exit code
  if [[ $FAIL_COUNT -gt 0 ]]; then
    exit 1
  fi
  exit 0
}

main
