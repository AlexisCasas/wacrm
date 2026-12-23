#!/usr/bin/env bash
# ORDER-SCHEDULED-MSG-01: two workers claim the same due message at once, then a person cancels while a worker holds it.
# Disposable database only (the synthetic data stays). Usage: <script> <db-url>
set -euo pipefail
DB=${1:?db url}
run() { psql "$DB" -X -At -v ON_ERROR_STOP=1 "$@"; }

ids=$(run <<'SQL'
DO $$
DECLARE u uuid := gen_random_uuid(); acct uuid; ct uuid := gen_random_uuid(); cv uuid := gen_random_uuid(); o uuid := gen_random_uuid(); m uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users(id, email) VALUES (u, 'scheduled-msg-race-' || u || '@example.invalid');
  SELECT account_id INTO acct FROM public.profiles WHERE user_id = u;
  INSERT INTO public.order_scheduled_message_settings(account_id, enabled) VALUES (acct, true);
  INSERT INTO public.contacts(id, account_id, user_id, phone, name) VALUES (ct, acct, u, '51900000012', 'race');
  INSERT INTO public.conversations(id, account_id, user_id, contact_id) VALUES (cv, acct, u, ct);
  INSERT INTO public.order_confirmations(id, account_id, conversation_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, acct, cv, ct, 'race', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'SM-race-' || o, 'held');
  INSERT INTO public.order_scheduled_messages(id, account_id, order_id, contact_id, conversation_id, kind, body, send_at, next_attempt_at, request_key, created_by, updated_by)
    VALUES (m, acct, o, ct, cv, 'text', 'synthetic', now(), now(), gen_random_uuid(), u, u);
  PERFORM set_config('qa.ids', m::text, false);
END $$;
SELECT current_setting('qa.ids');
SQL
)
MSG=$(printf '%s\n' "$ids" | tail -1)
tmp=$(mktemp -d)

# A keeps its claim uncommitted while B claims: B must skip the row, not wait and take it.
run -c "begin" -c "select jsonb_array_length(public.claim_order_scheduled_messages(1))" -c "select pg_sleep(2)" -c "commit" >"$tmp/a" &
sleep 0.5
B=$(run -c "select jsonb_array_length(public.claim_order_scheduled_messages(1))")
# The same cancel the application runs: it waits for the claim and then matches nothing.
C=$(run -c "with x as (update public.order_scheduled_messages set status = 'cancelled', version = version + 1 where id = '$MSG' and status = 'scheduled' and version = 1 returning 1) select count(*) from x")
wait
A=$(grep -Evx 'BEGIN|COMMIT' "$tmp/a" | grep . | head -1)
[ "$A $B $C" = "1 0 0" ] || { echo "FAIL: A=$A B=$B cancel=$C"; exit 1; }
[ "$(run -c "select status || '/' || attempts from public.order_scheduled_messages where id = '$MSG'")" = "sending/1" ] || { echo "FAIL: row"; exit 1; }
echo "ORDER_SCHEDULED_MESSAGES_RACE: PASS"
