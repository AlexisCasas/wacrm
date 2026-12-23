#!/usr/bin/env bash
# Real races between INDEPENDENT sessions for the packaging notice. Disposable local Supabase ONLY (GitHub Actions). Synthetic data only.
set -euo pipefail
shopt -s inherit_errexit # a failed fixture inside $(make_order) must stop the run

fail() { echo "SHALOM_PACKAGING_NOTICE_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }
new_id() { cat /proc/sys/kernel/random/uuid; }

sup="$(new_id)"
q "INSERT INTO auth.users (id, email) VALUES ('$sup','pkn-race-$sup@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_logistics_settings (account_id, shalom_voucher_direct_from, packaging_notice_enabled) VALUES ('$account', now() - interval '1 day', TRUE)"

make_order() { # -> order id, with voucher and photo
  local o c v d
  o="$(new_id)"; c="$(new_id)"; v="$(new_id)"; d="$(new_id)"
  local contact; contact="$(new_id)"
  q "INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES ('$contact','$sup','$account','5196$((RANDOM * 1000 + RANDOM))','race');
     INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES ('$c','$sup','$account','$contact');
     INSERT INTO public.messages (conversation_id, sender_type, content_type, content_text) VALUES ('$c','customer','text','hola');
     INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$o','$account','$c','race','900000000','Prod',1,10,'Lima','S','S','race-$o','held');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
       VALUES ('$v','$account','$o','voucher','pending_review','direct','v-$o','account-$account/orders/$o/vouchers/$v/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('$o','UTF8')),'hex'),'upload','$sup')" >/dev/null
  q "SELECT public.register_packaging_photo('$account','$sup','$o','$d','ph-$o','account-$account/orders/$o/evidence/$d/p.jpg','image/jpeg',10,repeat('a',64))" >/dev/null
  echo "$o"
}
begin_sql() { echo "SELECT public.begin_packaging_notice('$account','$sup','$1','$2')"; }
wait_for_lock() {
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%packaging_notice%' AND pid <> pg_backend_pid()")" -gt 0 ]] && return 0
    sleep 0.1
  done
  fail "session B never waited: the race did not overlap"
}
race() { # sql_a sql_b : A keeps its transaction open while B runs
  psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt > "$tmp/a" <<SQL &
BEGIN;
$1;
SELECT pg_sleep(3);
COMMIT;
SQL
  local a=$!
  sleep 1
  q "$2" > "$tmp/b" &
  local b=$!
  wait_for_lock
  wait "$a"; wait "$b"
}

# 1. two operators at once: exactly one claim
o="$(make_order)"
race "$(begin_sql "$o" k-a)" "$(begin_sql "$o" k-b)"
grep -q '"reason": "in_progress"' "$tmp/b" || fail "second operator: $(cat "$tmp/b")"
[[ "$(q "SELECT count(*) FROM public.order_packaging_notices WHERE order_id='$o'")" == 1 ]] || fail "more than one attempt"

# 2. double click: same key, one attempt
o="$(make_order)"
race "$(begin_sql "$o" k-same)" "$(begin_sql "$o" k-same)"
[[ "$(q "SELECT count(*) FROM public.order_packaging_notices WHERE order_id='$o'")" == 1 ]] || fail "double click created two attempts"

# 3. a cancellation that commits first stops the send that was about to start
o="$(make_order)"
q "$(begin_sql "$o" k-c)" >/dev/null
notice="$(q "SELECT id FROM public.order_packaging_notices WHERE order_id='$o'")"
race "SELECT public.order_payments_lock('$o');
INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name) VALUES ('$account','$o','race','$sup','s')" \
  "SELECT public.mark_packaging_notice_sending('$account','$sup','$notice')"
grep -q '"reason": "order_cancelled"' "$tmp/b" || fail "cancel race: $(cat "$tmp/b")"
[[ "$(q "SELECT status FROM public.order_packaging_notices WHERE id='$notice'")" == failed ]] || fail "cancelled send not closed"

echo "SHALOM_PACKAGING_NOTICE_CONCURRENCY=PASS"
