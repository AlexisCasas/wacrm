#!/usr/bin/env bash
# OLVA-FIX-02 schema compatibility checks on a DISPOSABLE loopback Supabase (never production).
# Usage (cwd = the project whose supabase is running):  compat.sh <step>   HEAD_DIR must point at the FIX-02 checkout.
set -euo pipefail
: "${HEAD_DIR:?HEAD_DIR required}"
URL="$(bash "$HEAD_DIR/scripts/qa/voucher-drafts/db-url.sh")"
M1="$HEAD_DIR/supabase/migrations/20261224000000_manual_receipt_withdrawal.sql"
M2="$HEAD_DIR/supabase/migrations/20261224000001_manual_packaging_restart.sql"
ROLLBACK="$HEAD_DIR/supabase/release/olva-fix02-rollback.sql"
OUT="${COMPAT_OUT:-${RUNNER_TEMP:-.}/compat-out}"; mkdir -p "$OUT"
# Same session limits production uses when applying migrations.
prod_psql() { PGOPTIONS='-c lock_timeout=3s -c statement_timeout=60s' psql "$URL" -X -q -v ON_ERROR_STOP=1 "$@"; }
snap() { # $1 = file; signatures (+ body hash) of the two replaced functions and the status CHECK
  psql "$URL" -X -At -v ON_ERROR_STOP=1 -c "
    SELECT p.proname||'('||pg_get_function_identity_arguments(p.oid)||') -> '||pg_get_function_result(p.oid)
           ||' secdef='||p.prosecdef||' acl='||coalesce(p.proacl::text,'')||' cfg='||coalesce(p.proconfig::text,'')||' body='||md5(p.prosrc)
    FROM pg_proc p WHERE p.pronamespace='public'::regnamespace
      AND p.proname IN ('start_manual_carrier_packaging','claim_manual_packaging_dispatch') ORDER BY 1;
    SELECT 'check '||conname||' '||pg_get_constraintdef(oid) FROM pg_constraint WHERE conname='manual_carrier_packaging_status_check';" > "$1"
}
sig_only() { sed -E 's/ body=[0-9a-f]+//' "$1" | grep -v '^check '; }
ms() { echo $(( ( $(date +%s%N) - $1 ) / 1000000 )); }
case "${1:?step}" in
  baseline)
    snap "$OUT/snap-base.txt"; cat "$OUT/snap-base.txt"
    [ "$(grep -c '^start_\|^claim_' "$OUT/snap-base.txt")" = 2 ] || { echo 'expected exactly one overload of each function' >&2; exit 1; }
    psql "$URL" -X -At -c "SELECT 1 FROM pg_class WHERE relname='order_manual_carrier_document_withdrawals'" | grep -q . && { echo 'FIX-02 already applied to the baseline' >&2; exit 1; } || true ;;
  load)
    t=$(date +%s%N)
    psql "$URL" -X -q -v ON_ERROR_STOP=1 <<'SQL'
BEGIN;
SET LOCAL session_replication_role = replica;   -- synthetic orphan rows (QA marker started_by below); removed by "unload"
INSERT INTO public.order_manual_carrier_packaging (account_id, order_id, receipt_document_id, status, started_by)
SELECT gen_random_uuid(), gen_random_uuid(), gen_random_uuid(), (ARRAY['packing','processed','finalized'])[1 + i % 3], '00000000-0000-4000-8000-0000000000fe'
FROM generate_series(1, 200000) i;
COMMIT;
SQL
    echo "loaded 200000 synthetic packaging rows in $(ms "$t") ms"
    psql "$URL" -X -At -c "SELECT count(*) FROM public.order_manual_carrier_packaging" ;;
  unload)
    psql "$URL" -X -q -v ON_ERROR_STOP=1 -c "SET session_replication_role = replica; DELETE FROM public.order_manual_carrier_packaging WHERE started_by='00000000-0000-4000-8000-0000000000fe';" ;;
  locktest) # a concurrent transaction on the table must make the migration FAIL FAST (lock_timeout) and leave NO partial change
    psql "$URL" -X -q -c "BEGIN; LOCK TABLE public.order_manual_carrier_packaging IN ROW EXCLUSIVE MODE; SELECT pg_sleep(15); COMMIT;" >/dev/null &
    holder=$!; sleep 2
    t=$(date +%s%N); set +e
    err="$(prod_psql -f "$M2" 2>&1)"; rc=$?
    set -e; took=$(ms "$t")
    echo "migration under contention: rc=$rc after ${took} ms"; echo "$err" | tail -2
    [ "$rc" != 0 ] || { echo 'migration should have failed on lock_timeout' >&2; exit 1; }
    echo "$err" | grep -qi 'lock timeout\|canceling statement due to lock' || { echo 'expected a lock timeout error' >&2; exit 1; }
    [ "$took" -lt 8000 ] || { echo 'failure was not fast' >&2; exit 1; }
    wait "$holder" || true
    snap "$OUT/snap-after-locktest.txt"; diff "$OUT/snap-base.txt" "$OUT/snap-after-locktest.txt" && echo 'no partial change after the failed attempt' ;;
  migrate)
    for f in "$M1" "$M2"; do
      t=$(date +%s%N); prod_psql -f "$f"; echo "applied $(basename "$f") in $(ms "$t") ms"
    done
    snap "$OUT/snap-new.txt"; cat "$OUT/snap-new.txt"
    # start_manual_carrier_packaging and claim_manual_packaging_dispatch are NOT replaced: even the body hash must match.
    diff <(grep -v '^check ' "$OUT/snap-base.txt") <(grep -v '^check ' "$OUT/snap-new.txt") && echo 'EXISTING FUNCTIONS UNCHANGED (signature, result, grants, config and body hash)'
    grep -q "'restarted'" "$OUT/snap-new.txt" || { echo 'status check not widened' >&2; exit 1; } ;;
  rerun) # idempotent / re-executable: second and third application succeed and change nothing
    for i in 1 2; do for f in "$M1" "$M2"; do t=$(date +%s%N); prod_psql -f "$f"; echo "re-applied $(basename "$f") (#$i) in $(ms "$t") ms"; done; done
    snap "$OUT/snap-rerun.txt"; diff "$OUT/snap-new.txt" "$OUT/snap-rerun.txt" && echo 'RE-EXECUTION IS IDEMPOTENT' ;;
  rollback-refusal) # a restarted row must make the recovery script refuse, changing nothing
    psql "$URL" -X -q -c "SET session_replication_role = replica; INSERT INTO public.order_manual_carrier_packaging (account_id,order_id,receipt_document_id,status,started_by) VALUES (gen_random_uuid(),gen_random_uuid(),gen_random_uuid(),'restarted','00000000-0000-4000-8000-0000000000fe');"
    set +e; err="$(prod_psql -f "$ROLLBACK" 2>&1)"; rc=$?; set -e
    [ "$rc" != 0 ] && echo "$err" | grep -q FIX02_ROLLBACK_REFUSED || { echo "rollback did not refuse: $err" >&2; exit 1; }
    snap "$OUT/snap-refused.txt"; diff "$OUT/snap-new.txt" "$OUT/snap-refused.txt" && echo 'ROLLBACK REFUSED, NOTHING CHANGED'
    "$0" unload ;;
  rollback)
    t=$(date +%s%N); prod_psql -f "$ROLLBACK"; echo "recovery SQL applied in $(ms "$t") ms"
    snap "$OUT/snap-rolled.txt"; diff "$OUT/snap-base.txt" "$OUT/snap-rolled.txt" && echo 'RECOVERY RESTORES FUNCTIONS (body hash), GRANTS AND CHECK EXACTLY'
    prod_psql -c "SELECT count(*) FROM public.order_manual_carrier_document_withdrawals" >/dev/null && echo 'additive FIX-02 tables kept' ;;
  *) echo "unknown step" >&2; exit 2 ;;
esac
