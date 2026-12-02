#!/usr/bin/env bash
# Runs the multi-statement behaviour test with psql (supabase db query cannot run BEGIN ... ROLLBACK scripts). Local disposable database only.
set -euo pipefail
cd "$(dirname "$0")/../../.."
psql "$(bash scripts/qa/voucher-drafts/db-url.sh)" -X -v ON_ERROR_STOP=1 -f supabase/ci/order-voucher-drafts-test.sql 2>&1 | tee /tmp/voucher-drafts-sql.log
grep -c '^NOTICE:  PASS\|PASS ' /tmp/voucher-drafts-sql.log | sed 's/^/SQL_PASS_COUNT=/'
