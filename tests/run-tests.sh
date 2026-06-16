#!/usr/bin/env bash
# ============================================================
#  BitDive — Unified Test Runner
#
#  Runs all test suites in the correct order.
#  Use after deployment to verify everything works end-to-end.
#
#  Usage:
#    bash run-tests.sh [OPTIONS]
#
#  Options:
#    --env FILE        Path to .env
#    --compose FILE    Path to docker-compose.yml
#    --regression-only Run only regression tests (no live checks)
#    --acceptance-only Run only acceptance tests (skip regression)
#    --quick           Skip slow acceptance checks
#    --timeout SECS    Max wait per service (default: 120)
#    --strict          Treat warnings as failures
#    --json            JSON output
#    -v, --verbose     Verbose output
#    -h, --help        Show help
# ============================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

# Pass-through args
REGRESSION_ARGS=()
ACCEPTANCE_ARGS=()
RUN_REGRESSION=true
RUN_ACCEPTANCE=true

while [[ $# -gt 0 ]]; do
  case "$1" in
    --regression-only)
      RUN_ACCEPTANCE=false; shift ;;
    --acceptance-only)
      RUN_REGRESSION=false; shift ;;
    --quick)
      ACCEPTANCE_ARGS+=("--quick"); shift ;;
    --strict)
      REGRESSION_ARGS+=("--strict"); shift ;;
    --json)
      ACCEPTANCE_ARGS+=("--json"); shift ;;
    --timeout)
      ACCEPTANCE_ARGS+=("--timeout" "$2"); shift 2 ;;
    --env)
      REGRESSION_ARGS+=("--env" "$2")
      ACCEPTANCE_ARGS+=("--env" "$2"); shift 2 ;;
    --compose)
      REGRESSION_ARGS+=("--compose" "$2")
      ACCEPTANCE_ARGS+=("--compose" "$2"); shift 2 ;;
    -v|--verbose)
      REGRESSION_ARGS+=("-v")
      ACCEPTANCE_ARGS+=("-v"); shift ;;
    -h|--help)
      sed -n '2,22p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
done

echo -e "${BOLD}"
echo "  ╔══════════════════════════════════════════════╗"
echo "  ║   BitDive Test Suite — Full Run              ║"
echo "  ╚══════════════════════════════════════════════╝"
echo -e "${NC}"

TOTAL_START=$SECONDS
REGRESSION_EXIT=0
ACCEPTANCE_EXIT=0

# ── Phase 1: Regression (config validation, no running deployment needed) ──
if $RUN_REGRESSION; then
  echo -e "${CYAN}[Phase 1/2] Regression Tests (config validation)${NC}"
  echo "────────────────────────────────────────────────"
  if bash "$SCRIPT_DIR/regression-test.sh" "${REGRESSION_ARGS[@]}"; then
    echo -e "${GREEN}[Phase 1] PASSED${NC}"
  else
    REGRESSION_EXIT=$?
    echo -e "${RED}[Phase 1] FAILED (exit=$REGRESSION_EXIT)${NC}"
  fi
  echo ""
fi

# ── Phase 2: Acceptance (live service checks) ──
if $RUN_ACCEPTANCE; then
  echo -e "${CYAN}[Phase 2/2] Acceptance Tests (live service checks)${NC}"
  echo "────────────────────────────────────────────────"
  if bash "$SCRIPT_DIR/acceptance-test.sh" "${ACCEPTANCE_ARGS[@]}"; then
    echo -e "${GREEN}[Phase 2] PASSED${NC}"
  else
    ACCEPTANCE_EXIT=$?
    echo -e "${RED}[Phase 2] FAILED (exit=$ACCEPTANCE_EXIT)${NC}"
  fi
  echo ""
fi

# ── Summary ──
TOTAL_ELAPSED=$((SECONDS - TOTAL_START))
echo -e "${BOLD}============================================================${NC}"
echo -e "${BOLD}  Test Run Complete (${TOTAL_ELAPSED}s)${NC}"
echo -e "${BOLD}============================================================${NC}"

if $RUN_REGRESSION; then
  if [[ $REGRESSION_EXIT -eq 0 ]]; then
    echo -e "  Regression:  ${GREEN}PASSED${NC}"
  else
    echo -e "  Regression:  ${RED}FAILED${NC}"
  fi
fi

if $RUN_ACCEPTANCE; then
  if [[ $ACCEPTANCE_EXIT -eq 0 ]]; then
    echo -e "  Acceptance:  ${GREEN}PASSED${NC}"
  else
    echo -e "  Acceptance:  ${RED}FAILED${NC}"
  fi
fi

echo -e "${BOLD}============================================================${NC}"

if [[ $REGRESSION_EXIT -ne 0 || $ACCEPTANCE_EXIT -ne 0 ]]; then
  exit 1
fi
exit 0
