#!/usr/bin/env bash
# Real concurrent sessions on the DISPOSABLE database. Session A holds the per-order lock for 1 s; session B arrives meanwhile.
set -euo pipefail
url="$(bash scripts/qa/voucher-drafts/db-url.sh)"
q() { psql "$url" -XAtq -v ON_ERROR_STOP=1 -c "$1"; }
fail=0
setup() {
  q "DO \$\$ DECLARE o uuid:=gen_random_uuid(); l uuid:=gen_random_uuid(); d uuid:=gen_random_uuid(); e uuid:=gen_random_uuid(); a uuid; BEGIN
    INSERT INTO auth.users(id,email) VALUES (l,'r-'||l||'@example.invalid'); SELECT account_id INTO a FROM public.profiles WHERE user_id=l;
    UPDATE public.profiles SET operational_role='logistics' WHERE user_id=l;
    INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled) VALUES (a,true,true,true) ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=true;
    INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status) VALUES (o,a,NULL,'QA','900000000','P',1,10,'Lima','QA','QA','r-'||o,'held');
    PERFORM public.configure_order_tracking_mode(a,l,o,'manual','Olva');
    PERFORM public.register_manual_carrier_document(a,l,o,d,'d-'||o,'account-'||a||'/orders/'||o||'/manual-carrier/a.jpg','a.jpg','image/jpeg',10,repeat('a',64));
    PERFORM public.start_manual_carrier_packaging(a,l,o,d);
    PERFORM public.register_manual_packaging_evidence(a,l,o,e,'p-'||o,'account-'||a||'/orders/'||o||'/manual-packaging-evidence/p.jpg','p.jpg','image/jpeg',10,repeat('b',64));
    CREATE TABLE IF NOT EXISTS public.qa_ids(a uuid,l uuid,o uuid,e uuid); TRUNCATE public.qa_ids; INSERT INTO public.qa_ids VALUES (a,l,o,e); END \$\$;"
  IFS='|' read -r A L O E <<<"$(q 'select a,l,o,e from public.qa_ids')"
}
confirm() { echo "select public.confirm_manual_carrier_packaging('$A','$L','$O','$E','$1')->>'ok'"; }
restart() { echo "select public.restart_manual_carrier_packaging('$A','$L','$O','$1','x')->>'ok'"; }
send() { echo "select public.claim_manual_packaging_dispatch('$A','$L','$O','$1','pedido_embalado_listo','es')->>'ok'"; }
finalize() { echo "select public.transition_manual_carrier_status('$A','$L','$O','finalize')->>'ok'"; }
race() { # name, sqlA, sqlB, expected "A B"
  for it in 1 2 3 4 5; do
    setup; a_sql="$(eval "$2")"; b_sql="$(eval "$3")"
    psql "$url" -XAtq -v ON_ERROR_STOP=1 -c "BEGIN" -c "$a_sql" -c "select pg_sleep(1)" -c "COMMIT" > a.out &
    sleep 0.3; b="$(q "$b_sql")"; wait; got="$(grep -E '^(true|false)$' a.out) $b"
    final="$(q "select status||'/'||(select count(*) from public.order_manual_packaging_confirmations where order_id='$O')||'/'||(select count(*) from public.order_manual_packaging_dispatches where order_id='$O') from public.order_manual_carrier_packaging where order_id='$O'")"
    if [ "$got" = "$4" ] && [ "$final" = "$5" ]; then echo "PASS  $1 #$it: A/B=$got final=$final"; else echo "FAIL  $1 #$it: A/B=$got (want $4) final=$final (want $5)"; fail=1; fi
  done
}
race "confirm vs confirm, different keys" 'confirm k-a' 'confirm k-b' "true false" "processed/1/0"
race "confirm vs confirm, same key (double click)" 'confirm k-s' 'confirm k-s' "true true" "processed/1/0"
race "confirm vs restart" 'confirm k-a' 'restart r-b' "true false" "processed/1/0"
race "restart vs confirm" 'restart r-a' 'confirm k-b' "true false" "restarted/0/0"
race "confirm vs template send" 'confirm k-a' 'send s-b' "true false" "processed/1/0"
race "template send vs confirm" 'send s-a' 'confirm k-b' "true false" "packing/0/1"
race "confirm vs finalize" 'confirm k-a' 'finalize' "true true" "finalized/1/0"
race "finalize vs confirm" 'finalize' 'confirm k-b' "false true" "processed/1/0"
q 'drop table public.qa_ids'
exit $fail
