#!/usr/bin/env bash
# Fase 3 · F3-02B: real races between INDEPENDENT PostgreSQL sessions: two preparations, two senders, and a delivery arriving while a sender
# takes its last look. Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Nothing is sent.
set -euo pipefail

fail() { echo "SHALOM_PICKUP_NOTICES_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c2c000-0000-4000-8000-000000000001"
o1="f3c2c000-0000-4000-8000-0000000000a1"
o2="f3c2c000-0000-4000-8000-0000000000a2"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','ntc-race-sup@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.message_templates (user_id, account_id, name, language, category, body_text, status)
     VALUES ('$sup','$account','qa_race_recojo','es','Utility','Hola {{1}}','APPROVED');
   INSERT INTO public.shalom_pickup_notice_settings (account_id, enabled, send_enabled, notify_from) VALUES ('$account', TRUE, TRUE, '2020-01-01T00:00:00Z');
   INSERT INTO public.shalom_pickup_notice_policies (account_id, kind, decision, template_name, template_language, template_params)
     VALUES ('$account','d12_customer','approved','qa_race_recojo','es','[\"customer_name\"]')"

# an order with its chat, dated at destination 12 days ago and confirmed still waiting just now
waiting() { # order key number
  q "WITH c AS (INSERT INTO public.contacts (user_id, account_id, phone, name) VALUES ('$sup','$account','5192000000$3','NTC race') RETURNING id),
          v AS (INSERT INTO public.conversations (user_id, account_id, contact_id) SELECT '$sup','$account', id FROM c RETURNING id)
     INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       SELECT '$1','$account', id, 'NTC race','900000000','Prod',1,10,'Lima','Seller','Seller','NTC-RACE-$2','held' FROM v;
     INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode,
                                         destination_entered_at, destination_entered_source, last_raw, last_success_at, next_poll_at, created_by)
       VALUES ('$1','$account','5000000$3','AB12','at_destination','active',1, date_trunc('second', now() - interval '12 days'),'shalom',
               jsonb_build_object('destino_fecha', to_char(date_trunc('second', now() - interval '12 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')),
               now(), now(), '$sup')"
}
prepare="SELECT public.prepare_shalom_pickup_notices('$account')::text"
claim="SELECT count(*) FROM public.claim_shalom_pickup_notices('$account')"

# hold NAME SQL: runs SQL and keeps the transaction (and its locks) open for a few seconds in the background.
hold() {
  PGAPPNAME="ntc_a_$1" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$2;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='ntc_a_$1' AND wait_event='PgSleep'")" == "1" ]] && return 0
    sleep 0.1
  done
  fail "$1: the first session never held"
}

waiting "$o1" 1 1
hold prepare "$prepare"
b="$(q "$prepare")"; wait "$pid_a"
[[ "$(cat "$tmp/a")" == *'"created": 1'* && "$b" == *'"created": 0'* ]] || fail "two preparations: $(cat "$tmp/a") / $b"
[[ "$(q "SELECT count(*) FROM public.shalom_pickup_notices WHERE account_id='$account'")" == "1" ]] || fail "duplicate notice"
echo "SHALOM_PICKUP_NOTICES_RACE_PREPARE=PASS"

hold claim "$claim"
b="$(q "$claim")"; wait "$pid_a"
[[ "$(cat "$tmp/a")" == "1" && "$b" == "0" ]] || fail "two senders: $(cat "$tmp/a") / $b"
echo "SHALOM_PICKUP_NOTICES_RACE_CLAIM=PASS"

# a delivery being applied by the real poll function (it holds the shipment lock) while the sender takes its last look: the sender waits and then sends nothing
waiting "$o2" 2 2
q "$prepare" >/dev/null
[[ "$(q "$claim")" == "1" ]] || fail "second claim"
read -r notice token <<<"$(q "SELECT id || ' ' || claim_token FROM public.shalom_pickup_notices WHERE order_id='$o2'")"
hold delivery "SELECT public.apply_shipment_poll('$account','$o2',NULL,1,now(),now(),'cron','ok',200,10,'delivered','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,now())::text"
started="$(date +%s)"
mark="$(q "SELECT public.mark_shalom_pickup_notice_sending('$account','$notice','$token')::text")"
elapsed=$(( $(date +%s) - started )); wait "$pid_a"
(( elapsed >= 2 )) || fail "the sender did not wait for the delivery (${elapsed}s)"
[[ "$mark" == *'"ok": false'* && "$mark" == *picked_up* ]] || fail "sent after a delivery: $mark"
echo "SHALOM_PICKUP_NOTICES_RACE_DELIVERY=PASS"
echo "SHALOM_PICKUP_NOTICES_CONCURRENCY=PASS"
