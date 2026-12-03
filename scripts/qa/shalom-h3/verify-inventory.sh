#!/usr/bin/env bash
# Synthetic database only. Uses existing H1 fixture path, never production.
set -euo pipefail
url="$(bash scripts/qa/voucher-drafts/db-url.sh)"
q(){ psql "$url" -X -qAt -v ON_ERROR_STOP=1 "$@"; }
user="e3000000-0000-4000-8000-000000000001"
q <<SQL
INSERT INTO auth.users (id,aud,role,email,encrypted_password,email_confirmed_at,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
VALUES ('$user','authenticated','authenticated','h3-audit@example.invalid','',now(),'{}'::jsonb,'{}'::jsonb,now(),now());
UPDATE public.profiles SET operational_role='supervisor',account_role='owner' WHERE user_id='$user';
INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
SELECT account_id,true,true,true FROM public.profiles WHERE user_id='$user' ON CONFLICT(account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true;
INSERT INTO public.order_shipment_settings(account_id,shalom_tracking_enabled,shalom_auto_register_from_voucher)
SELECT account_id,true,false FROM public.profiles WHERE user_id='$user' ON CONFLICT(account_id) DO UPDATE SET shalom_tracking_enabled=true,shalom_auto_register_from_voucher=false;
SQL
account="$(q -c "SELECT account_id FROM public.profiles WHERE user_id='$user'")"
for i in 1 2 3 4; do
 o="$(uuidgen)"; d="$(uuidgen)"
 q -c "INSERT INTO public.order_confirmations(id,account_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status) VALUES ('$o','$account','H3 synthetic','900000001','Prod',1,10,'Lima','Seller','Seller','h3-$o','held')" >/dev/null
 q -c "SELECT public.register_order_document('$account','$user','$d','$o',NULL,'h3-$d','account-$account/orders/$o/vouchers/$d/v.pdf','v.pdf','application/pdf',1000,encode(sha256(convert_to('$d','UTF8')),'hex'),false)->>'ok'" | grep -qx true
 case "$i" in
 1) guide='{"shalom_number":"86000001","shalom_code":"H301"}';;
 2) guide='{"shalom_number":"86000002"}';;
 *) guide='{"shalom_number":"86000003","shalom_code":"H303"}';;
 esac
 q -c "SELECT public.review_order_document('$account','$user','$d','validate',NULL,'$guide'::jsonb)->>'ok'" | grep -qx true
 if [[ "$i" == 1 ]]; then
   pilot_order="$o"; pilot_doc="$d"
   q -c "SELECT public.start_order_packaging('$account','$user','$o')" >/dev/null
 fi
done
fingerprint(){ q -c "SELECT md5(COALESCE(string_agg(to_jsonb(s)::text,',' ORDER BY s.id),'')) FROM public.order_shipments s WHERE account_id='$account'"; }
before="$(fingerprint)"
result="$(DATABASE_URL="$url" bash scripts/ops/shalom-h3/inventory.sh "$account")"
jq -e '.validated_total==4 and .without_shipment==4 and .outcomes.candidate_register==1 and .outcomes.identifiers_missing==1 and .outcomes.guide_in_use_review==2 and .logistics_status.packing==1 and .flags.auto_register_enabled==false' <<<"$result" >/dev/null
exact="$(q -c "BEGIN READ ONLY; SELECT public.reconcile_shalom_voucher_shipments('$account','$user',false,25,NULL)::text; COMMIT")"
jq -e '.ok==true and .applied==false and .processed==4 and .counts.eligible_register==1 and .counts.identifiers_missing==1 and .counts.guide_in_use==2' <<<"$exact" >/dev/null
[[ "$(fingerprint)" == "$before" ]]
[[ "$(q -c "SELECT count(*) FROM public.order_shipment_polls WHERE account_id='$account'")" == 0 ]]
[[ "$(q -c "SELECT count(*) FROM public.order_shipment_messages WHERE account_id='$account'")" == 0 ]]
if grep -Eq '8600000[123]|H30[13]|900000001|H3 synthetic' <<<"$result"; then echo "H3 unexpected identifying output"; exit 1; fi
echo "H3_INVENTORY_QA=PASS (4 synthetic vouchers; 1 eligible, 1 incomplete, 2 conflicts; exact H1 dry-run agrees; no shipment, poll or message writes)"

# Exercise the exact approved-order gate, with no provider or customer calls.
pilot(){ q -v account="$account" -v actor="$user" -v order_id="$pilot_order" -v document_id="$1" -v apply="$2" -f scripts/ops/shalom-h3/pilot-register.sql; }
pilot "$pilot_doc" false
[[ "$(fingerprint)" == "$before" ]]
if pilot '00000000-0000-4000-8000-000000000001' true; then echo "stale approved document was accepted"; exit 1; fi
[[ "$(fingerprint)" == "$before" ]]
q -c "UPDATE public.order_shipment_settings SET shalom_auto_register_from_voucher=true WHERE account_id='$account'" >/dev/null
pilot "$pilot_doc" true
[[ "$(q -c "SELECT count(*) FROM public.order_shipments WHERE account_id='$account' AND order_id='$pilot_order' AND identifier_source='voucher_auto'")" == 1 ]]
[[ "$(q -c "SELECT count(*) FROM public.order_shipments WHERE account_id='$account'")" == 1 ]]
if pilot "$pilot_doc" true; then echo "already registered pilot unexpectedly accepted"; exit 1; fi
[[ "$(q -c "SELECT count(*) FROM public.order_shipments WHERE account_id='$account'")" == 1 ]]
[[ "$(q -c "SELECT count(*) FROM public.order_shipment_polls WHERE account_id='$account'")" == 0 ]]
[[ "$(q -c "SELECT count(*) FROM public.order_shipment_messages WHERE account_id='$account'")" == 0 ]]
echo "H3_PILOT_QA=PASS (exact target, stale voucher refused, repeated apply refused, no external calls)"
