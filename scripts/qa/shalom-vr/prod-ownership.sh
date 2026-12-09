#!/usr/bin/env bash
# QA-03 integration rehearsal on the DISPOSABLE database: reproduce production's MIXED table ownership (read-only metadata query,
# 2026-12-09), then apply the VR migrations the only way they can be applied there. Argument: folder holding the held-back VR files.
set -euo pipefail
held="$1"
db="$(bash scripts/qa/voucher-drafts/db-url.sh)"
admin="${db/\/\/postgres:/\/\/supabase_admin:}"
q() { psql "$1" -X -v ON_ERROR_STOP=1 -qAt "${@:2}"; }

for t in order_admin_closures order_customer_template_dispatches order_documents order_finalizations order_financials order_logistics \
         order_logistics_events order_logistics_settings order_manual_deliveries order_payment_events order_payment_settings order_payments \
         order_shipment_alerts order_shipment_events order_shipment_messages order_shipment_polls order_shipment_settings \
         order_shipment_voucher_messages order_shipments order_template_dispatches order_total_corrections; do
  q "$admin" -c "ALTER TABLE public.$t OWNER TO supabase_admin; GRANT ALL ON public.$t TO postgres;"
done
q "$admin" -c "ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON TABLES TO postgres, anon, authenticated, service_role;
               ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON FUNCTIONS TO postgres, anon, authenticated, service_role;
               ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON SEQUENCES TO postgres, anon, authenticated, service_role;"
[ "$(q "$db" -c "SELECT rolsuper::text||'/'||rolbypassrls::text FROM pg_roles WHERE rolname='postgres'")" = "false/true" ]

# negative control: as postgres the first migration cannot be applied (nothing is left behind, single transaction)
if psql "$db" -X -v ON_ERROR_STOP=1 -1 -q -f "$held"/20270115000000_*.sql >"$held/as-postgres.log" 2>&1; then
  echo "expected a refusal as postgres" >&2; exit 1
fi
grep -q "must be owner of table order_logistics_settings" "$held/as-postgres.log"
echo "PASS control: applying as postgres is refused (must be owner of table order_logistics_settings)"

fp() { q "$db" -f scripts/qa/shalom-vr/fingerprint.sql | LC_ALL=C sort; }
fp > "$held/before.fp"
# the four functions VR redefines are byte for byte what production runs (read-only md5(prosrc), 2026-12-09)
got="$(q "$db" -c "SELECT proname||' '||md5(prosrc) FROM pg_proc WHERE pronamespace='public'::regnamespace AND proname IN
  ('correct_order_payment','order_logistics_guard','order_payments_check_evidence','order_voucher_notice_sent') ORDER BY 1")"
[ "$got" = "correct_order_payment 4c2bdf2d49cd4930d873ebaba4e409c4
order_logistics_guard 01b5ebae19b554da0eef765df0b2d8bf
order_payments_check_evidence 62cb919e5944f4b5a07b15112495bb87
order_voucher_notice_sent 21a821a1e8ea4b8ab49254709c7f1cce" ] || { echo "disposable database differs from production: $got" >&2; exit 1; }
echo "PASS the functions VR redefines start identical to production"

files=("$held"/202701150000*.sql); [ "${#files[@]}" = 11 ]
all=(); for f in "${files[@]}"; do all+=(-f "$f"); done
echo "DO \$\$ BEGIN RAISE EXCEPTION 'injected_failure'; END \$\$;" > "$held/fail.sql"
must_fail() { # label, expected message, psql arguments: the apply must fail AND leave the schema untouched
  local label="$1" want="$2"; shift 2
  if psql "$admin" -X -v ON_ERROR_STOP=1 -1 -q "$@" >"$held/fail.log" 2>&1; then echo "$label: expected a failure" >&2; exit 1; fi
  grep -q "$want" "$held/fail.log" || { echo "$label: unexpected error" >&2; cat "$held/fail.log" >&2; exit 1; }
  fp | diff "$held/before.fp" - >/dev/null || { echo "$label: schema left half applied" >&2; exit 1; }
  echo "PASS $label: refused and nothing was left behind"
}
between=(); for f in "${files[@]:0:10}"; do between+=(-f "$f"); done
must_fail "failure between 000009 and 000010" injected_failure "${between[@]}" -f "$held/fail.sql" -f "${files[10]}"
must_fail "failure after 000010" injected_failure "${all[@]}" -f "$held/fail.sql"
psql "$admin" -X -q -c "BEGIN; LOCK TABLE public.order_logistics_settings IN ACCESS SHARE MODE; SELECT pg_sleep(20); COMMIT;" >/dev/null &
holder=$!; sleep 3
PGOPTIONS='-c lock_timeout=2s' must_fail "busy table with lock_timeout" "lock timeout" "${all[@]}"
wait "$holder"

# ONE transaction for the whole set: the way it must be integrated (000009 alone leaves payment corrections broken until 000010)
apply() { PGOPTIONS='-c lock_timeout=5s' psql "$admin" -X -v ON_ERROR_STOP=1 -1 -q "${all[@]}"; }
apply
echo "PASS applied as supabase_admin in one transaction: ${#files[@]} migrations"
fp > "$held/after.fp"
changed="$(LC_ALL=C comm -23 "$held/before.fp" "$held/after.fp" | cut -d'|' -f1,2 | sed 's/(.*//' | tr '\n' ' ')"
[ "$changed" = "F|correct_order_payment F|order_logistics_guard F|order_payments_check_evidence F|order_voucher_notice_sent " ] \
  || { echo "unexpected change to existing objects: $changed" >&2; exit 1; }
LC_ALL=C comm -23 "$held/before.fp" "$held/after.fp" | while IFS='|' read -r _ sig owner acl _; do
  grep -qF "F|$sig|$owner|$acl|" "$held/after.fp" || { echo "owner or grants changed: $sig" >&2; exit 1; }
done
echo "PASS only the four functions change among existing objects, keeping owner and grants"
LC_ALL=C comm -13 "$held/before.fp" "$held/after.fp" | cut -d'|' -f1 | LC_ALL=C sort | uniq -c | tr '\n' ' '; echo "<- added objects by type"
if apply >"$held/fail.log" 2>&1; then echo "second application: expected a failure" >&2; exit 1; fi
grep -q "already exists" "$held/fail.log"; fp | diff "$held/after.fp" - >/dev/null
echo "PASS accidental second application: refused and nothing changed"

psql "$db" -X -v ON_ERROR_STOP=1 -q <<'SQL'
DO $$
DECLARE bad text;
BEGIN
  SELECT string_agg(p.proname, ', ') INTO bad FROM pg_proc p
   WHERE p.pronamespace='public'::regnamespace AND p.proname ~ '(voucher_replacement|shalom_voucher_(destination|recipient|replacement)|order_vr_|guard_current_customer_voucher_claim)'
     AND p.prosecdef AND (pg_get_userbyid(p.proowner) <> 'postgres' OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE'));
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'SECURITY DEFINER functions with a wrong owner or open to clients: %', bad; END IF;
  SELECT string_agg(c.relname, ', ') INTO bad FROM pg_class c
   WHERE c.relnamespace='public'::regnamespace AND c.relkind='r' AND c.relname ~ '^order_voucher_(replacement|destination|recipient)_'
     AND (NOT c.relrowsecurity OR has_table_privilege('anon',c.oid,'SELECT,INSERT,UPDATE,DELETE') OR has_table_privilege('authenticated',c.oid,'INSERT,UPDATE,DELETE')
          OR NOT has_table_privilege('postgres',c.oid,'SELECT') OR NOT has_table_privilege('postgres',c.oid,'INSERT'));
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'VR tables with wrong privileges: %', bad; END IF;
  IF (SELECT count(*) FROM pg_class WHERE relnamespace='public'::regnamespace AND relkind='r' AND relname ~ '^order_voucher_(replacement|destination|recipient)_') <> 5
    THEN RAISE EXCEPTION 'expected 5 VR tables'; END IF;
END $$;
NOTIFY pgrst, 'reload schema';
SQL
echo "PASS VR tables and SECURITY DEFINER functions are closed to clients"

# recovery on an unused VR schema: back to exactly the previous schema, and VR can be applied again
psql "$admin" -X -v ON_ERROR_STOP=1 -q -f supabase/release/shalom-vr-recovery.sql
fp | diff "$held/before.fp" - || { echo "recovery did not restore the schema" >&2; exit 1; }
echo "PASS SQL recovery restores the exact previous schema (definitions, owners, grants)"
apply
fp | diff "$held/after.fp" - >/dev/null || { echo "second apply differs" >&2; exit 1; }
psql "$db" -X -q -c "NOTIFY pgrst, 'reload schema'"
echo "PASS applied again after recovery with the same result"
