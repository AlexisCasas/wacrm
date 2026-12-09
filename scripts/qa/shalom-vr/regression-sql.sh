#!/usr/bin/env bash
# Every non-destructive SQL / concurrency suite of the repository, one PASS/FAIL line each; never stops at the first failure.
# The same list runs on the production commit and on the integration: only a difference is a regression.
set -uo pipefail
results="$1"; logs="$2"; mkdir -p "$logs"
db="$(bash scripts/qa/voucher-drafts/db-url.sh)"
record() { local name="$1"; shift; if "$@" >"$logs/$(basename "$name").log" 2>&1; then echo "$name|PASS"; else echo "$name|FAIL"; fi >>"$results"; }
for f in supabase/ci/*.sql scripts/qa/whatsapp-calling/*.sql scripts/qa/shalom-h2/verify.sql; do
  record "$f" psql "$db" -X -v ON_ERROR_STOP=1 -f "$f"
done
for s in scripts/qa/voucher-drafts/run-sql.sh scripts/qa/voucher-drafts/verify-concurrency.sh scripts/qa/shalom-h1/run-sql.sh \
         scripts/qa/shalom-h1/verify-concurrency.sh scripts/qa/shalom-h2/verify-concurrency.sh scripts/qa/whatsapp-calling/verify-concurrency.sh \
         scripts/qa/whatsapp-calling/verify-terminal-concurrency.sh scripts/qa/whatsapp-calling/verify-signal-terminal-concurrency.sh; do
  record "$s" bash "$s"
done
cat "$results"
