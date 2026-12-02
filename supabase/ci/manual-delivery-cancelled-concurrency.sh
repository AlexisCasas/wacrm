#!/usr/bin/env bash
# Fase 3 · F3-05B.1: real races between INDEPENDENT PostgreSQL sessions for the manual delivery of a CANCELLED order: cancellation then delivery, delivery then
# cancellation, the same with the order fully paid, and two simultaneous deliveries. Each race must really overlap (session B seen waiting on a lock) and
# the final state is asserted. Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "MANUAL_DELIVERY_CANCELLED_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c5b000-0000-4000-8000-000000000001"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','md-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE)"

new_id() { cat /proc/sys/kernel/random/uuid; }

recorded_payment() { # order key amount -> payment id
  q "SELECT public.register_order_payment('$account','$sup','$1','$2','$3','advance',NULL,NULL,now(),NULL,NULL)->>'payment_id'"
}
packed() { # order key: ready_for_dispatch, built the way the F3-03A fixture builds it; the order carries its conversation
  local contact conv msg evid disp voucher
  contact="$(new_id)"; conv="$(new_id)"; msg="$(new_id)"; evid="$(new_id)"; disp="$(new_id)"; voucher="$(new_id)"
  q "INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES ('$contact','$sup','$account','5190$((RANDOM * 1000 + RANDOM))','MD $2');
     INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES ('$conv','$sup','$account','$contact');
     INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','$conv','MD race','900000000','Prod',1,10,'Lima','Seller','Seller','MD-RACE-$2','held');
     INSERT INTO public.messages (id, conversation_id, sender_type, content_type, content_text) VALUES ('$msg','$conv','customer','text','synthetic');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
       VALUES ('$voucher','$account','$1','voucher','pending_review','direct','MD-v-$2','account-$account/orders/x/vouchers/$voucher/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('v-$2','UTF8')),'hex'),'upload','$sup');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
       VALUES ('$evid','$account','$1','evidence','active','direct','MD-e-$2','account-$account/orders/x/evidence/e.jpg','e.jpg','image/jpeg',10,encode(sha256(convert_to('e-$2','UTF8')),'hex'),'chat_message','$msg','$sup');
     INSERT INTO public.order_template_dispatches (id, account_id, order_id, request_key, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
       VALUES ('$disp','$account','$1','MD-d-$2','$evid','$conv','tpl','es','$sup');
     ALTER TABLE public.order_logistics DISABLE TRIGGER order_logistics_guard;
     INSERT INTO public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, evidence_document_id, packaging_started_at, packaging_completed_at, packaging_completed_by, completed_dispatch_id)
       VALUES ('$1','$account','ready_for_dispatch','$voucher',now(),'$evid',now(),now(),'$sup','$disp');
     ALTER TABLE public.order_logistics ENABLE TRIGGER order_logistics_guard"
}

cancel_sql() { echo "SELECT public.cancel_order_confirmation('$account','$sup','$1','race',$2)::text"; }
confirm_sql() { echo "SELECT public.confirm_order_payment('$account','$sup','$1',1)::text"; }
manual_sql() { echo "SELECT public.mark_order_delivered_manual('$account','$sup','$1','race')::text"; }

state() { # order: what the order looks like now
  q "SELECT format('payments=%s confirmed=%s cancelled=%s refund_required=%s manual_delivery=%s finalized=%s',
       (SELECT count(*) FROM public.order_payments WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_payments WHERE order_id='$1' AND status='confirmed'),
       (SELECT count(*) FROM public.order_cancellations WHERE order_id='$1'),
       (SELECT COALESCE(string_agg(refund_required::text, ','), '-') FROM public.order_cancellations WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_manual_deliveries WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_finalizations WHERE order_id='$1' AND cleared_at IS NULL))"
}

# race NAME ORDER SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock; both must end without a SQL error.
race() {
  local name="$1" order="$2" a="$3" b="$4" waited=0
  PGAPPNAME="md_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='md_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="md_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='md_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped (B was seen waiting) and both sessions ended"
}

# a field of the first line one session printed
fieldp() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) #>> '{$2}'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

# 1. cancellation first, delivery after: the delivery waits, then is refused
o="$(new_id)"; packed "$o" md1
race cancel_then_delivery "$o" "$(cancel_sql "$o" FALSE)" "$(manual_sql "$o")"
expect "the cancellation is applied" "$(fieldp a changed)" "true"
expect "the delivery waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "cancelled, not delivered, not finalised" "$(state "$o")" "payments=0 confirmed=0 cancelled=1 refund_required=false manual_delivery=0 finalized=0"

# 2. delivery first, cancellation after: the cancellation waits, then is refused as before
o="$(new_id)"; packed "$o" md2
race delivery_then_cancel "$o" "$(manual_sql "$o")" "$(cancel_sql "$o" FALSE)"
expect "the delivery is applied" "$(fieldp a changed)" "true"
expect "the cancellation waited and was refused" "$(fieldp b reason)" "order_closed"
expect "delivered, not cancelled" "$(state "$o")" "payments=0 confirmed=0 cancelled=0 refund_required=- manual_delivery=1 finalized=0"

# 3. the order fully paid: the supervisor cancels with acknowledgement while a delivery is attempted
o="$(new_id)"; packed "$o" md3; p="$(recorded_payment "$o" md-pay3 10)"
[[ "$(q "$(confirm_sql "$p")" | head -n1 | cut -c1-11)" == '{"ok": true' ]] || fail "fixture: the payment was not confirmed"
race paid_cancel_then_delivery "$o" "$(cancel_sql "$o" TRUE)" "$(manual_sql "$o")"
expect "the cancellation is applied and the refund is owed" "$(fieldp a refund_required)" "true"
expect "the delivery waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "paid and cancelled: not delivered, not finalised, money kept" "$(state "$o")" "payments=1 confirmed=1 cancelled=1 refund_required=true manual_delivery=0 finalized=0"

# 4. two simultaneous deliveries of a normal order: one delivery
o="$(new_id)"; packed "$o" md4
race delivery_then_delivery "$o" "$(manual_sql "$o")" "$(manual_sql "$o")"
expect "the first records it" "$(fieldp a changed)" "true"
expect "the second is the same delivery" "$(fieldp b changed)" "false"
expect "one delivery" "$(state "$o")" "payments=0 confirmed=0 cancelled=0 refund_required=- manual_delivery=1 finalized=0"

echo "MANUAL_DELIVERY_CANCELLED_CONCURRENCY=PASS"
