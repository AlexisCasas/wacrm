#!/usr/bin/env bash
# Fase 3 · F3-05B.4: real races between INDEPENDENT PostgreSQL sessions for recording a send that already left (R6e): the recording of `sent` against the cancellation, in both
# orders, the confirmation of an uncertain send against the cancellation, and two simultaneous recordings. Each race must really overlap (session B seen waiting on a lock) and the
# final state is asserted. The send itself is SIMULATED: no call to Meta exists here (SQL only). The network call holds NO database lock: `mark_template_dispatch_sending` has
# committed `sending` and the recording is a later, separate transaction, which is exactly what the sequences below reproduce.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "RECORD_SENT_AFTER_CANCEL_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c5d000-0000-4000-8000-000000000001"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }
# a call that must answer {"ok": true ...}: anything else stops the script (a fixture problem, not a result)
must() { local out; out="$(q "$1")"; [[ "$(printf '%s' "$out" | head -n1 | cut -c1-11)" == '{"ok": true' ]] || fail "fixture step refused: $(printf '%s' "$out" | head -n1 | cut -c1-200)"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','rs-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE)"

new_id() { cat /proc/sys/kernel/random/uuid; }

begin_sql() { echo "SELECT public.begin_template_dispatch('$account','$sup','$1','$2','tpl','es')::text"; }
mark_sql() { echo "SELECT public.mark_template_dispatch_sending('$account','$sup','$1')::text"; }
finish_sent_sql() { echo "SELECT public.finish_template_dispatch('$account','$sup','$1','sent',NULL,'$2')::text"; }
finish_uncertain_sql() { echo "SELECT public.finish_template_dispatch('$account','$sup','$1','uncertain',NULL,NULL,'probe_uncertain')::text"; }
resolve_sql() { echo "SELECT public.resolve_template_dispatch('$account','$sup','$1','$2')::text"; }
cancel_sql() { echo "SELECT public.cancel_order_confirmation('$account','$sup','$1','race',FALSE)::text"; }
dispatch_of() { q "SELECT id FROM public.order_template_dispatches WHERE order_id='$1' ORDER BY claimed_at DESC LIMIT 1"; }

# an order whose template dispatch is in `sending` (the send may have happened), built through the REAL operations: validated voucher, packaging started, evidence selected,
# claimed, go-ahead given. Sets $order and $dispatch.
sending() { # key
  local contact conv msg voucher evid
  order="$(new_id)"; contact="$(new_id)"; conv="$(new_id)"; msg="$(new_id)"; voucher="$(new_id)"; evid="$(new_id)"
  q "INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES ('$contact','$sup','$account','5190$((RANDOM * 1000 + RANDOM))','RS $1');
     INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES ('$conv','$sup','$account','$contact');
     INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$order','$account','$conv','RS race','900000000','Prod',1,10,'Lima','Seller','Seller','RS-RACE-$1','held');
     INSERT INTO public.messages (id, conversation_id, sender_type, content_type, content_text) VALUES ('$msg','$conv','customer','text','synthetic');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
       VALUES ('$voucher','$account','$order','voucher','pending_review','direct','RS-v-$1','account-$account/orders/x/vouchers/$voucher/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('v-$1','UTF8')),'hex'),'upload','$sup')"
  must "SELECT public.review_order_document('$account','$sup','$voucher','validate',NULL,'{\"amount\":\"10.00\",\"operation\":\"rs-$1\"}'::jsonb)::text"
  must "SELECT public.start_order_packaging('$account','$sup','$order')::text"
  must "SELECT public.select_order_evidence('$account','$sup','$order','$msg','$evid','rs-evid-$1','account-$account/orders/$order/evidence/$evid/e.jpg','e.jpg','image/jpeg',10,encode(sha256(convert_to('rs-evid-$1','UTF8')),'hex'))::text"
  must "$(begin_sql "$order" "k-$1")"
  dispatch="$(dispatch_of "$order")"
  [[ -n "$dispatch" ]] || fail "$1: no dispatch"
  must "$(mark_sql "$dispatch")"
}

state() { # order: dispatch, logistics, cancellation, money
  q "SELECT format('dispatches=[%s] wamid=%s logistics=%s cancelled=%s payments=%s',
       (SELECT COALESCE(string_agg(status || '#' || attempt, ',' ORDER BY claimed_at), '-') FROM public.order_template_dispatches WHERE order_id='$1'),
       (SELECT COALESCE(max(wamid), '-') FROM public.order_template_dispatches WHERE order_id='$1'),
       (SELECT COALESCE(string_agg(status, ','), '-') FROM public.order_logistics WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_cancellations WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_payments WHERE order_id='$1'))"
}

# race NAME ORDER SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock; both must end without a SQL error.
race() {
  local name="$1" a="$3" b="$4" waited=0
  PGAPPNAME="rs_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='rs_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="rs_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='rs_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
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

# 1. the recording first, the cancellation after: the packaging is completed, then the order is cancelled (unchanged behaviour)
sending rs1
race finish_sent_then_cancel "$order" "$(finish_sent_sql "$dispatch" wamid.rs1)" "$(cancel_sql "$order")"
expect "the send is recorded and the packaging completed" "$(fieldp a order_status)" "ready_for_dispatch"
expect "the cancellation waited and was applied" "$(fieldp b changed)" "true"
expect "sent, ready for dispatch, then cancelled" "$(state "$order")" "dispatches=[sent#1] wamid=wamid.rs1 logistics=ready_for_dispatch cancelled=1 payments=0"

# 2. R6e: the cancellation first, the recording after (the message left while the order was being cancelled)
sending rs2
race cancel_then_finish_sent "$order" "$(cancel_sql "$order")" "$(finish_sent_sql "$dispatch" wamid.rs2)"
expect "the cancellation is applied" "$(fieldp a changed)" "true"
expect "the recording waited and succeeded" "$(fieldp b status)" "sent"
expect "and says the order did not advance" "$(fieldp b order_cancelled)" "true"
expect "sent with its wamid, the order NOT advanced, cancelled" "$(state "$order")" "dispatches=[sent#1] wamid=wamid.rs2 logistics=packing cancelled=1 payments=0"

# 3. the same for a person confirming an uncertain send
sending rs3
q "$(finish_uncertain_sql "$dispatch")" >/dev/null
race cancel_then_resolve_sent "$order" "$(cancel_sql "$order")" "$(resolve_sql "$dispatch" confirmed_sent)"
expect "the cancellation is applied" "$(fieldp a changed)" "true"
expect "the confirmation waited and was recorded" "$(fieldp b status)" "sent"
expect "and says the order did not advance" "$(fieldp b order_cancelled)" "true"
expect "sent by confirmation, the order NOT advanced, cancelled" "$(state "$order")" "dispatches=[sent#1] wamid=- logistics=packing cancelled=1 payments=0"

# 4. two simultaneous recordings of the same answer: one recording
sending rs4
race finish_then_finish "$order" "$(finish_sent_sql "$dispatch" wamid.rs4)" "$(finish_sent_sql "$dispatch" wamid.rs4)"
expect "the first records it" "$(fieldp a changed)" "true"
expect "the second is the same recording" "$(fieldp b changed)" "false"
expect "one recording" "$(state "$order")" "dispatches=[sent#1] wamid=wamid.rs4 logistics=ready_for_dispatch cancelled=0 payments=0"

echo "RECORD_SENT_AFTER_CANCEL_CONCURRENCY=PASS"
