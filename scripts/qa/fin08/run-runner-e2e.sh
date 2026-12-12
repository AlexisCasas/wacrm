#!/usr/bin/env bash
# End-to-end test of scripts/ops/fin08/reconcile.py against a disposable CI database with ALL migrations applied. Usage: run-runner-e2e.sh <db_url>
set -euo pipefail
url="$1"; run="python3 scripts/ops/fin08/reconcile.py"; tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fix="$(psql "$url" -X -qAt -v ON_ERROR_STOP=1 -f supabase/ci/fin08-runner-fixture.sql | grep '^FIXTURE|')"
export FIN08_ACCOUNT_ID="$(echo "$fix" | cut -d'|' -f2)" ACTOR_USER_ID="$(echo "$fix" | cut -d'|' -f3)"
export FIN08_PSQL="psql $url" FIN08_STATE="$tmp/state"
psql "$url" -X -qAt -v ON_ERROR_STOP=1 -v account_id="$FIN08_ACCOUNT_ID" -v closed_before="$(date -u -d '+1 day' +%Y-%m-%dT%H:%M:%SZ)" -v pen_verified=true -f scripts/qa/fin07/dry-run-v2.sql > "$tmp/manifest.json"
sha="$(sha256sum "$tmp/manifest.json" | cut -d' ' -f1)"
python3 - "$tmp/manifest.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1])); s = m['summary']
assert m['schema'] == 'FIN07_DRY_RUN_V2' and s['unknown_date_support'] is True, s
assert s['eligible_balance_orders'] == 3 and s['eligible_balance_PEN'] == '160.00', s
assert all('ledger_hash' in r for r in m['rows']), 'rows must carry the ledger hash the SQL function compares'
print('manifest OK', json.dumps(s))
PY
fails() { if "$@" > "$tmp/out" 2>&1; then echo "SHOULD HAVE FAILED: $*"; cat "$tmp/out"; exit 1; else echo "refused as expected: $(tail -1 "$tmp/out" | cut -c1-140)"; fi; }
openargs=(--manifest "$tmp/manifest.json" --dry-run-sql scripts/qa/fin07/dry-run-v2.sql --attestation ACTA-QA-0001)
fails $run open "${openargs[@]}" --manifest-sha256 "$(printf 'x%.0s' {1..64})" --execute
$run open "${openargs[@]}" --manifest-sha256 "$sha"
$run open "${openargs[@]}" --manifest-sha256 "$sha" --execute
fails $run open "${openargs[@]}" --manifest-sha256 "$sha" --execute
fails $run batch --limit 2 --execute
$run batch --limit 1 --execute
fails $run batch --limit 11 --execute
$run status
$run batch --limit 10 --execute
$run batch --limit 10 | grep -q "batch: 0 orders"
$run close --execute
fails $run batch --limit 1 --execute
$run status
psql "$url" -X -qAt -v ON_ERROR_STOP=1 -v acc="$FIN08_ACCOUNT_ID" <<'SQL' | tee "$tmp/db"
select 'historical payments|' || count(*) || '|' || sum(amount) || '|' || count(*) filter (where paid_at is null and paid_at_precision = 'unknown') from public.order_payments where account_id = :'acc'::uuid and source = 'historical_formal_close' and status = 'confirmed';
select 'origin|' || count(*) from public.order_financials where account_id = :'acc'::uuid and financial_origin = 'historical_formal_close';
select 'runs|' || count(*) || '|' || count(*) filter (where finished_at is not null) || '|' || coalesce(max((totals->>'reconciled')::int), -1) from public.fin08_reconciliation_runs where account_id = :'acc'::uuid;
SQL
grep -qx 'historical payments|3|160.00|3' "$tmp/db" && grep -qx 'origin|3' "$tmp/db" && grep -qx 'runs|1|1|3' "$tmp/db"
echo "FIN08_RUNNER_E2E=PASS"
