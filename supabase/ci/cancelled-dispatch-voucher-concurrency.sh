#!/usr/bin/env bash
# Fase 3 · F3-05B.3: real races between INDEPENDENT PostgreSQL sessions for the cancellation against the template dispatch (begin, mark sending, retry) and the review of a
# voucher. Each race must really overlap (session B seen waiting on a lock) and the final state is asserted. NO call to Meta exists here (SQL only).
# R6e (a cancellation that arrives after the go-ahead to send) is NOT closed by this migration: race 2 and 6 record that window as it is; see the F3-05B.3 document.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "CANCELLED_DISPATCH_VOUCHER_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c5c000-0000-4000-8000-000000000001"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','dv-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE)"

new_id() { cat /proc/sys/kernel/random/uuid; }

# an order in `packing` with its evidence selected (what begin_template_dispatch needs), with its conversation
packing() { # order key
  local contact conv msg evid voucher
  contact="$(new_id)"; conv="$(new_id)"; msg="$(new_id)"; evid="$(new_id)"; voucher="$(new_id)"
  q "INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES ('$contact','$sup','$account','5190$((RANDOM * 1000 + RANDOM))','DV $2');
     INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES ('$conv','$sup','$account','$contact');
     INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','$conv','DV race','900000000','Prod',1,10,'Lima','Seller','Seller','DV-RACE-$2','held');
     INSERT INTO public.messages (id, conversation_id, sender_type, content_type, content_text) VALUES ('$msg','$conv','customer','text','synthetic');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
       VALUES ('$voucher','$account','$1','voucher','pending_review','direct','DV-v-$2','account-$account/orders/x/vouchers/$voucher/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('v-$2','UTF8')),'hex'),'upload','$sup');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
       VALUES ('$evid','$account','$1','evidence','active','direct','DV-e-$2','account-$account/orders/x/evidence/e.jpg','e.jpg','image/jpeg',10,encode(sha256(convert_to('e-$2','UTF8')),'hex'),'chat_message','$msg','$sup');
     ALTER TABLE public.order_logistics DISABLE TRIGGER order_logistics_guard;
     INSERT INTO public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, evidence_document_id, packaging_started_at, packaging_started_by)
       VALUES ('$1','$account','packing','$voucher',now(),'$evid',now(),'$sup');
     ALTER TABLE public.order_logistics ENABLE TRIGGER order_logistics_guard"
}
# an order with ONLY a pending voucher (no logistics row yet)
voucher_order() { # order key voucher
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','DV race','900000000','Prod',1,10,'Lima','Seller','Seller','DV-RACE-$2','held');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
       VALUES ('$3','$account','$1','voucher','pending_review','direct','DV-v-$2','account-$account/orders/x/vouchers/$3/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('v-$2','UTF8')),'hex'),'upload','$sup')"
}

cancel_sql() { echo "SELECT public.cancel_order_confirmation('$account','$sup','$1','race',FALSE)::text"; }
begin_sql() { echo "SELECT public.begin_template_dispatch('$account','$sup','$1','$2','tpl','es')::text"; }
mark_sql() { echo "SELECT public.mark_template_dispatch_sending('$account','$sup','$1')::text"; }
finish_failed_sql() { echo "SELECT public.finish_template_dispatch('$account','$sup','$1','failed',NULL,NULL,'probe_failed')::text"; }
review_sql() { echo "SELECT public.review_order_document('$account','$sup','$1','$2',NULL,'{\"amount\":\"10.00\",\"operation\":\"$3\"}'::jsonb)::text"; }
dispatch_of() { q "SELECT id FROM public.order_template_dispatches WHERE order_id='$1' ORDER BY claimed_at DESC LIMIT 1"; }

state() { # order: dispatches, logistics, cancellation, vouchers
  q "SELECT format('dispatches=[%s] logistics=%s cancelled=%s vouchers=[%s]',
       (SELECT COALESCE(string_agg(status || '#' || attempt, ',' ORDER BY claimed_at), '-') FROM public.order_template_dispatches WHERE order_id='$1'),
       (SELECT COALESCE(string_agg(status, ','), '-') FROM public.order_logistics WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_cancellations WHERE order_id='$1'),
       (SELECT COALESCE(string_agg(status, ',' ORDER BY created_at), '-') FROM public.order_documents WHERE order_id='$1' AND kind='voucher'))"
}

# race NAME ORDER SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock; both must end without a SQL error.
race() {
  local name="$1" order="$2" a="$3" b="$4" waited=0
  PGAPPNAME="dv_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='dv_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="dv_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='dv_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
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

# 1. R6a: the cancellation first, the go-ahead to send after: refused, the dispatch stays claimed
o="$(new_id)"; packing "$o" dv1; q "$(begin_sql "$o" k1)" >/dev/null; d="$(dispatch_of "$o")"
race cancel_then_mark_sending "$o" "$(cancel_sql "$o")" "$(mark_sql "$d")"
expect "the cancellation is applied" "$(fieldp a changed)" "true"
expect "the go-ahead waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "claimed, never sending; cancelled" "$(state "$o")" "dispatches=[claimed#1] logistics=packing cancelled=1 vouchers=[pending_review]"

# 2. R6e window, recorded as it is: the go-ahead first, the cancellation after (the send may already be in flight; NOT closed by this migration)
o="$(new_id)"; packing "$o" dv2; q "$(begin_sql "$o" k2)" >/dev/null; d="$(dispatch_of "$o")"
race mark_sending_then_cancel "$o" "$(mark_sql "$d")" "$(cancel_sql "$o")"
expect "the go-ahead was given" "$(fieldp a status)" "sending"
expect "the cancellation waited and was applied" "$(fieldp b changed)" "true"
expect "sending and cancelled: the window of R6e" "$(state "$o")" "dispatches=[sending#1] logistics=packing cancelled=1 vouchers=[pending_review]"

# 3. a first begin against the cancellation
o="$(new_id)"; packing "$o" dv3
race cancel_then_begin "$o" "$(cancel_sql "$o")" "$(begin_sql "$o" k3)"
expect "the begin waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "no dispatch was created" "$(state "$o")" "dispatches=[-] logistics=packing cancelled=1 vouchers=[pending_review]"

# 4. R6b: the retry of a failed dispatch against the cancellation
o="$(new_id)"; packing "$o" dv4; q "$(begin_sql "$o" k4)" >/dev/null; d="$(dispatch_of "$o")"
q "$(mark_sql "$d")" >/dev/null; q "$(finish_failed_sql "$d")" >/dev/null
race cancel_then_retry "$o" "$(cancel_sql "$o")" "$(begin_sql "$o" k4)"
expect "the retry waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "still the failed attempt 1" "$(state "$o")" "dispatches=[failed#1] logistics=packing cancelled=1 vouchers=[pending_review]"

# 5. R6c/R6d: the review of a pending voucher against the cancellation
v="$(new_id)"; o="$(new_id)"; voucher_order "$o" dv5 "$v"
race cancel_then_validate "$o" "$(cancel_sql "$o")" "$(review_sql "$v" validate op-5)"
expect "the validation waited and was refused" "$(fieldp b reason)" "order_cancelled"
expect "the voucher is still pending, no logistics row" "$(state "$o")" "dispatches=[-] logistics=- cancelled=1 vouchers=[pending_review]"

# 6. the validation first, the cancellation after: validated, then cancelled (the cancellation is not blocked by a voucher)
v="$(new_id)"; o="$(new_id)"; voucher_order "$o" dv6 "$v"
race validate_then_cancel "$o" "$(review_sql "$v" validate op-6)" "$(cancel_sql "$o")"
expect "the validation is applied" "$(fieldp a status)" "validated"
expect "the cancellation waited and was applied" "$(fieldp b changed)" "true"
expect "validated and cancelled" "$(state "$o")" "dispatches=[-] logistics=voucher_validated cancelled=1 vouchers=[validated]"

# 7. two simultaneous begins with the same key on a normal order: one dispatch
o="$(new_id)"; packing "$o" dv7
race begin_then_begin "$o" "$(begin_sql "$o" k7)" "$(begin_sql "$o" k7)"
expect "the first claims" "$(fieldp a attempt)" "1"
expect "the second is the same operation" "$(fieldp b reason)" "in_progress"
expect "one dispatch" "$(state "$o")" "dispatches=[claimed#1] logistics=packing cancelled=0 vouchers=[pending_review]"

echo "CANCELLED_DISPATCH_VOUCHER_CONCURRENCY=PASS"
