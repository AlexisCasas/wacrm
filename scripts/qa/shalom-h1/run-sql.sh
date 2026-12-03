#!/usr/bin/env bash
# WACRM-SHALOM-H1 behaviour test (multi-statement, BEGIN ... ROLLBACK) with psql. Local disposable database only.
set -euo pipefail
cd "$(dirname "$0")/../../.."
log="$(mktemp)"
psql "$(bash scripts/qa/voucher-drafts/db-url.sh)" -X -v ON_ERROR_STOP=1 -f supabase/ci/shalom-auto-register-test.sql 2>&1 | tee "$log"
echo "SHALOM_H1_SQL_PASS_COUNT=$(grep -c 'NOTICE:  PASS' "$log")"
