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

snapshot="SELECT proname||'|'||pg_get_userbyid(proowner)||'|'||coalesce(proacl::text,'') FROM pg_proc WHERE pronamespace='public'::regnamespace
  AND proname IN ('correct_order_payment','order_logistics_guard','order_payments_check_evidence','order_voucher_notice_sent') ORDER BY 1"
before="$(q "$db" -c "$snapshot")"
# ONE transaction for the whole set: the way it must be integrated (000009 alone leaves payment corrections broken until 000010)
args=(); for f in "$held"/202701150000*.sql; do args+=(-f "$f"); done
psql "$admin" -X -v ON_ERROR_STOP=1 -1 -q "${args[@]}"
echo "PASS applied as supabase_admin in one transaction: $(ls "$held"/202701150000*.sql | wc -l) migrations"
[ "$before" = "$(q "$db" -c "$snapshot")" ] || { echo "owner or grants of an existing function changed" >&2; exit 1; }
echo "PASS the four redefined production functions keep owner and grants"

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
