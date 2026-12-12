#!/usr/bin/env bash
# D03 races on a DISPOSABLE local database only: two people correcting the same decision, and two refund records competing for the
# same planned amount. Exactly one of each pair may win. The synthetic rows stay in the throwaway database (history is immutable).
set -euo pipefail
db_url="$(supabase status -o env | awk -F= '$1 == "DB_URL" { gsub(/"/, "", $2); print $2 }')"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || { echo "non-loopback database prohibited"; exit 1; }
q() { psql "$db_url" -X -q -At -v ON_ERROR_STOP=1 "$@"; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

read -r acc sup order < <(q -F ' ' <<'SQL'
CREATE TEMP TABLE r (u uuid, a uuid, o uuid);
DO $$
DECLARE u uuid := gen_random_uuid(); a uuid; o uuid := gen_random_uuid(); c uuid := gen_random_uuid(); v uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'ad-race-' || u || '@example.invalid');
  SELECT account_id INTO a FROM public.profiles WHERE user_id = u;
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id = u;
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (a, TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES (a, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET order_payments_enabled = TRUE;
  INSERT INTO public.order_advance_settings (account_id, enabled) VALUES (a, TRUE);
  INSERT INTO public.order_cancellation_refund_settings (account_id, recording_enabled) VALUES (a, TRUE);
  INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES (c, u, a, '5199955' || floor(random() * 1e5)::int, 'race');
  INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v, u, a, c);
  INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination,
      seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, a, v, 'Race', '900000000', 'Sintetico', 1, 100, 'Lima', 'V', 'V', 'AD-race-' || o, 'held');
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (a, o, 'race', u, 'Sup', 100, TRUE);
  INSERT INTO r VALUES (u, a, o);
END $$;
SELECT a, u, o FROM r;
SQL
)

decide() { q -c "SELECT public.record_order_advance_decision('$acc','$sup','$order','$1',0,'yes',$2,'race',NULL)" >"$tmp/$1" 2>&1; }
decide race-dec-a 60 & decide race-dec-b 70 & wait
won=$(cat "$tmp"/race-dec-* | grep -c '"ok": true' || true)
stale=$(cat "$tmp"/race-dec-* | grep -c 'stale_version' || true)
rows=$(q -c "SELECT count(*) FROM public.order_advance_decisions WHERE order_id = '$order'")
[[ "$won" == 1 && "$stale" == 1 && "$rows" == 1 ]] || { echo "decision race failed: won=$won stale=$stale rows=$rows"; cat "$tmp"/race-dec-*; exit 1; }
echo "AD_RACE_DECISION=PASS"

planned=$(q -c "SELECT planned_amount FROM public.order_advance_decisions WHERE order_id = '$order'")
refund() {
  q -c "SELECT public.record_order_cancellation_refund('$acc','$sup','$order','$1','$2',40,'Yape','$1',(now() AT TIME ZONE 'America/Lima')::date,'race',
    'account-$acc/orders/$order/refund-proofs/$2/p.png', repeat('$3',64),'image/png',10)" >"$tmp/$1" 2>&1
}
refund race-ref-a "$(q -c 'SELECT gen_random_uuid()')" a & refund race-ref-b "$(q -c 'SELECT gen_random_uuid()')" b & wait
won=$(cat "$tmp"/race-ref-* | grep -c '"ok": true' || true)
total=$(q -c "SELECT COALESCE(sum(amount),0) FROM public.order_cancellation_refunds WHERE order_id = '$order'")
[[ "$won" == 1 && "$total" == "40.00" ]] || { echo "refund race failed: planned=$planned won=$won total=$total"; cat "$tmp"/race-ref-*; exit 1; }
echo "AD_RACE_REFUND=PASS"
