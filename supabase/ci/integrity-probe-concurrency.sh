#!/usr/bin/env bash
# Fase 3 · F3-05A: DIAGNOSTIC races between INDEPENDENT PostgreSQL sessions around the order cancellation (R8, and the R1/R3 orderings). It OBSERVES, it asserts no
# business policy: every "PROBE <id> :: ..." line is what today's code does. The script fails only when a fixture breaks or a race did not really overlap
# (session B was never seen waiting on a lock): an overlap-less race proves nothing and is reported as NOT EXERCISED.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "INTEGRITY_PROBE_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c5a000-0000-4000-8000-000000000001"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','ip-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE)"

new_id() { cat /proc/sys/kernel/random/uuid; }

order_row() { # order key: a plain order (payments are tracked because the settings exist before it)
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','IP race','900000000','Prod',1,10,'Lima','Seller','Seller','IP-RACE-$2','held')"
}
poll() { # order status instant
  echo "SELECT (public.apply_shipment_poll('$account','$1',NULL,1,'$3'::timestamptz,'$3'::timestamptz,'cron','ok',200,10,'$2','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,'$3'::timestamptz)->>'applied')"
}
in_transit() { # order key
  order_row "$1" "$2"
  q "INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by) VALUES ('$1','$account','12345678','AB12','$sup')"
  [[ "$(q "$(poll "$1" in_transit 2026-07-03T10:00:00Z)")" == "true" ]] || fail "$2: in_transit not applied"
}
recorded_payment() { # order key amount -> payment id
  q "SELECT public.register_order_payment('$account','$sup','$1','$2','$3','advance',NULL,NULL,now(),NULL,NULL)->>'payment_id'"
}
packed() { # order key: ready_for_dispatch, built the way the F3-03A fixture builds it
  local contact conv msg evid disp voucher
  contact="$(new_id)"; conv="$(new_id)"; msg="$(new_id)"; evid="$(new_id)"; disp="$(new_id)"; voucher="$(new_id)"
  # the order carries its conversation: an evidence document taken from a message must belong to the conversation of the order
  q "INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES ('$contact','$sup','$account','5190$((RANDOM * 1000 + RANDOM))','IP $2');
     INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES ('$conv','$sup','$account','$contact');
     INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','$conv','IP race','900000000','Prod',1,10,'Lima','Seller','Seller','IP-RACE-$2','held');
     INSERT INTO public.messages (id, conversation_id, sender_type, content_type, content_text) VALUES ('$msg','$conv','customer','text','synthetic');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by)
       VALUES ('$voucher','$account','$1','voucher','pending_review','direct','IP-v-$2','account-$account/orders/x/vouchers/$voucher/v.pdf','v.pdf','application/pdf',10,encode(sha256(convert_to('v-$2','UTF8')),'hex'),'upload','$sup');
     INSERT INTO public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, source_message_id, uploaded_by)
       VALUES ('$evid','$account','$1','evidence','active','direct','IP-e-$2','account-$account/orders/x/evidence/e.jpg','e.jpg','image/jpeg',10,encode(sha256(convert_to('e-$2','UTF8')),'hex'),'chat_message','$msg','$sup');
     INSERT INTO public.order_template_dispatches (id, account_id, order_id, request_key, evidence_document_id, conversation_id, template_name, template_language, actor_user_id)
       VALUES ('$disp','$account','$1','IP-d-$2','$evid','$conv','tpl','es','$sup');
     ALTER TABLE public.order_logistics DISABLE TRIGGER order_logistics_guard;
     INSERT INTO public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, evidence_document_id, packaging_started_at, packaging_completed_at, packaging_completed_by, completed_dispatch_id)
       VALUES ('$1','$account','ready_for_dispatch','$voucher',now(),'$evid',now(),now(),'$sup','$disp');
     ALTER TABLE public.order_logistics ENABLE TRIGGER order_logistics_guard"
}

cancel_sql() { echo "SELECT public.cancel_order_confirmation('$account','$sup','$1','race',$2)::text"; }
confirm_sql() { echo "SELECT public.confirm_order_payment('$account','$sup','$1',1)::text"; }
manual_sql() { echo "SELECT public.mark_order_delivered_manual('$account','$sup','$1','race')::text"; }
poll_text() { poll "$1" "$2" "$3" | sed 's/->>.applied.)$/)::text/'; }

state() { # order: what the order looks like now
  q "SELECT format('payments=%s confirmed=%s cancelled=%s refund_required=%s manual_delivery=%s finalized=%s tracking=%s',
       (SELECT count(*) FROM public.order_payments WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_payments WHERE order_id='$1' AND status='confirmed'),
       (SELECT count(*) FROM public.order_cancellations WHERE order_id='$1'),
       (SELECT COALESCE(string_agg(refund_required::text, ','), '-') FROM public.order_cancellations WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_manual_deliveries WHERE order_id='$1'),
       (SELECT count(*) FROM public.order_finalizations WHERE order_id='$1' AND cleared_at IS NULL),
       (SELECT COALESCE(string_agg(tracking_state || '/' || COALESCE(logistic_status,'registered'), ','), '-') FROM public.order_shipments WHERE order_id='$1'))"
}

# race NAME ORDER SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock; both must end without a SQL error.
race() {
  local name="$1" order="$2" a="$3" b="$4" waited=0
  PGAPPNAME="ip_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='ip_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="ip_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='ip_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: NOT EXERCISED, session B never waited for A"
  echo "RACE $name: overlapped (B was seen waiting) and both sessions ended"
  echo "PROBE $name :: A=$(head -n1 "$tmp/a" | cut -c1-260) | B=$(head -n1 "$tmp/b" | cut -c1-260) | final: $(state "$order")"
}

# ---- R8: the cancellation against a Shalom answer
o="$(new_id)"; in_transit "$o" r8a
race R8-1_cancel_then_poll "$o" "$(cancel_sql "$o" FALSE)" "$(poll_text "$o" at_destination 2026-08-01T12:00:00Z)"

o="$(new_id)"; in_transit "$o" r8b
race R8-2_poll_delivered_then_cancel "$o" "$(poll_text "$o" delivered 2026-08-01T12:00:00Z)" "$(cancel_sql "$o" FALSE)"

o="$(new_id)"; in_transit "$o" r8c
race R8-3_poll_destination_then_cancel "$o" "$(poll_text "$o" at_destination 2026-08-01T12:00:00Z)" "$(cancel_sql "$o" FALSE)"

# ---- R1: the cancellation against the confirmation of a recorded payment
o="$(new_id)"; order_row "$o" r1a; p="$(recorded_payment "$o" ip-r1a 5)"
race R1-5_cancel_then_confirm "$o" "$(cancel_sql "$o" FALSE)" "$(confirm_sql "$p")"

o="$(new_id)"; order_row "$o" r1b; p="$(recorded_payment "$o" ip-r1b 5)"
race R1-6_confirm_then_cancel "$o" "$(confirm_sql "$p")" "$(cancel_sql "$o" FALSE)"

# ---- R3: the cancellation against a manual delivery of a packed order
o="$(new_id)"; packed "$o" r3a
race R3-4_cancel_then_manual_delivery "$o" "$(cancel_sql "$o" FALSE)" "$(manual_sql "$o")"

o="$(new_id)"; packed "$o" r3b
race R3-5_manual_delivery_then_cancel "$o" "$(manual_sql "$o")" "$(cancel_sql "$o" FALSE)"

echo "INTEGRITY_PROBE_CONCURRENCY=COMPLETED (observations only, see the PROBE lines)"
