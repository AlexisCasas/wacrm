#!/usr/bin/env bash
# CLOSE-FOLLOWUP-01: two sessions close the same order at once, then two claim its follow-up at once: one closure, one send.
# Disposable database only (the closure rows are append-only, so the synthetic data stays). Usage: <script> <db-url>
set -euo pipefail
DB=${1:?db url}
run() { psql "$DB" -X -At -v ON_ERROR_STOP=1 "$@"; }

ids=$(run <<'SQL'
DO $$
DECLARE u uuid := gen_random_uuid(); acct uuid; ct uuid := gen_random_uuid(); cv uuid := gen_random_uuid(); o uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users(id, email) VALUES (u, 'close-followup-race-' || u || '@example.invalid');
  SELECT account_id INTO acct FROM public.profiles WHERE user_id = u;
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id = u;
  INSERT INTO public.order_integration_settings(account_id, confirm_enabled, logistics_mvp_enabled) VALUES (acct, true, true)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = true;
  INSERT INTO public.order_admin_close_followup_settings(account_id, enabled) VALUES (acct, true);
  INSERT INTO public.contacts(id, account_id, user_id, phone, name) VALUES (ct, acct, u, '51900000003', 'race');
  INSERT INTO public.conversations(id, account_id, user_id, contact_id) VALUES (cv, acct, u, ct);
  INSERT INTO public.messages(conversation_id, sender_type, content_type, content_text) VALUES (cv, 'customer', 'text', 'synthetic');
  INSERT INTO public.order_confirmations(id, account_id, conversation_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, acct, cv, ct, 'race', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'CF-race-' || o, 'held');
  INSERT INTO public.flows(account_id, user_id, name, status, trigger_type, entry_node_id) VALUES (acct, u, 'Ofertas Herramientas', 'active', 'keyword', 'start');
  PERFORM set_config('qa.ids', acct || ' ' || u || ' ' || o, false);
END $$;
SELECT current_setting('qa.ids');
SQL
)
read -r ACCT ACTOR ORDER <<<"$(printf '%s\n' "$ids" | tail -1)"
tmp=$(mktemp -d)

race() { # $1 = statement printing one value; A keeps its transaction open while B tries
  run -c "begin" -c "$1" -c "select pg_sleep(2)" -c "commit" >"$tmp/a" &
  sleep 0.5
  run -c "$1" >"$tmp/b"
  wait
  A=$(grep -Evx 'BEGIN|COMMIT' "$tmp/a" | grep . | head -1); B=$(cat "$tmp/b")
}

race "select public.close_order_administratively('$ACCT','$ACTOR','$ORDER') ->> 'changed'"
[ "$A $B" = "true false" ] || { echo "FAIL: closes A=$A B=$B"; exit 1; }
race "select jsonb_array_length(public.claim_admin_close_followups('$ORDER', false, 5))"
[ "$((A + B))" = 1 ] || { echo "FAIL: claims A=$A B=$B"; exit 1; }
[ "$(run -c "select count(*) || '/' || max(attempts) from public.order_admin_close_followups where order_id = '$ORDER'")" = "1/1" ] || { echo "FAIL: follow-up rows"; exit 1; }
echo "CLOSE_FOLLOWUP_RACE: PASS"
