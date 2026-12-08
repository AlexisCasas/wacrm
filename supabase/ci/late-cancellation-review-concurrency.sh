#!/usr/bin/env bash
# F3-03B: independent PostgreSQL sessions retry an identical review note and decide the same request at once.
# Disposable Supabase runner ONLY. Synthetic customer data. No real cancels/refunds.
set -euo pipefail
fail() { echo "F3_03B_REVIEW_RACE=FAIL ($1)" >&2; exit 1; }
db_url="$(supabase status -o env | awk -F= '$1 == "DB_URL" {gsub(/"/,"",$2);print $2}')"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "only local loopback DB allowed"
command -v psql >/dev/null || fail "missing psql"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }


actor="$(q "SELECT gen_random_uuid()")"
q "INSERT INTO auth.users(id,email) VALUES ('$actor','f303b-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$actor'")"
[[ "$account" =~ ^[a-f0-9-]{36}$ ]] || fail "synthetic account missing"
contact="$(q "SELECT gen_random_uuid()")"
conversation="$(q "SELECT gen_random_uuid()")"
order="$(q "SELECT gen_random_uuid()")"
doc="$(q "SELECT gen_random_uuid()")"
q "UPDATE public.profiles SET account_role='agent',operational_role='logistics'
     WHERE user_id='$actor' AND account_id='$account';
   INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
     VALUES('$account',TRUE,TRUE) ON CONFLICT(account_id)
     DO UPDATE SET logistics_mvp_enabled=TRUE;
   INSERT INTO public.logistics_incident_settings(account_id,enabled)
     VALUES('$account',TRUE);
   INSERT INTO public.late_cancellation_settings(account_id,requests_enabled)
     VALUES('$account',TRUE);
   INSERT INTO public.contacts(id,user_id,account_id,phone,name)
     VALUES('$contact','$actor','$account','51901777062','F303B race');
   INSERT INTO public.conversations(id,user_id,account_id,contact_id)
     VALUES('$conversation','$actor','$account','$contact');
   INSERT INTO public.order_confirmations
     (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
      seller_name,confirmed_by_name,request_key,delivery_status)
     VALUES('$order','$account','$conversation','F303B race','900000062','Synthetic item',1,10,
            'Lima','Synthetic','Synthetic','F303B-race-order','held');
   INSERT INTO public.order_documents
     (id,account_id,order_id,kind,status,association,request_key,storage_path,
      original_filename,mime_type,size_bytes,content_hash,source,uploaded_by)
     VALUES('$doc','$account','$order','voucher','pending_review','direct','F303B-race-voucher',
       'account-$account/orders/x/vouchers/$doc/v.pdf',
       'v.pdf','application/pdf',10,
       encode(sha256(convert_to('F303B-race','UTF8')),'hex'),'upload','$actor')"
request="$(q "SELECT public.request_late_cancellation('$account','$actor','F303B-race-request','$order','Synthetic cancellation')::text")"
request_id="$(printf '%s' "$request" | sed -nE 's/.*"request_id": "([0-9a-f-]{36})".*/\1/p')"
[[ "$request_id" =~ ^[a-f0-9-]{36}$ ]] || fail "request fixture missing"

note="SELECT public.record_late_cancellation_review_note('$account','$actor','$request_id','F303B-race-note','observation','Identical safe concurrent review')::text"
PGAPPNAME=f303b_note_a psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 >"$tmp/a" 2>"$tmp/ae" <<SQL &
BEGIN;
$note;
\\o /dev/null
SELECT pg_sleep(5);
COMMIT;
SQL
pid_a=$!
started=0
for _ in $(seq 1 100); do
  if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='f303b_note_a' AND wait_event='PgSleep'")" == 1 ]]; then
    started=1; break
  fi
  sleep 0.1
done
[[ "$started" == 1 ]] || fail "first session did not retain its transaction"
PGAPPNAME=f303b_note_b psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$note" >"$tmp/b" 2>"$tmp/be" &
pid_b=$!
waited=0
for _ in $(seq 1 40); do
  if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='f303b_note_b' AND wait_event_type='Lock'")" == 1 ]]; then
    waited=1; break
  fi
  sleep 0.1
done
wait "$pid_a" || fail "first session error"
wait "$pid_b" || fail "second session error"
[[ "$waited" == 1 ]] || fail "transactions did not overlap on a lock"
a_json="$(head -n 1 "$tmp/a")"
b_json="$(head -n 1 "$tmp/b")"
[[ "$a_json" == *'"replayed": false'* ]] ||
  fail "first insert not created"
[[ "$b_json" == *'"replayed": true'* ]] ||
  fail "second insert did not replay"
[[ "$(q "SELECT count(*) FROM public.late_cancellation_review_notes
  WHERE account_id='$account' AND request_id='$request_id'")" == 1 ]] || fail "duplicate notes exist"
[[ "$(q "SELECT count(*) FROM public.order_cancellations WHERE account_id='$account' AND order_id='$order'")" == 0 ]] || fail "unexpected cancellation"
[[ "$(q "SELECT count(*) FROM public.order_payments WHERE account_id='$account' AND order_id='$order'")" == 0 ]] || fail "unexpected payment"
echo "F3_03B_TWO_SESSION_REVIEW_NOTE_IDEMPOTENCY_PASS"

# ---- two decisions on the same request: one version, the other is told it is outdated ----
q "UPDATE public.late_cancellation_settings SET decisions_enabled = TRUE WHERE account_id='$account';
   INSERT INTO public.late_cancellation_approvers (account_id, user_id, approval_reference) VALUES ('$account','$actor','TEST-ONLY')"
decide() { echo "SELECT public.record_late_cancellation_decision('$account','$actor','$request_id','$1',0,'$2','race','race')::text"; }
PGAPPNAME=f303b_dec_a psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 >"$tmp/a" <<SQL &
BEGIN;
$(decide F303B-race-dec-a approved);
\\o /dev/null
SELECT pg_sleep(3);
COMMIT;
SQL
pid_a=$!
for _ in $(seq 1 100); do
  [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='f303b_dec_a' AND wait_event='PgSleep'")" == 1 ]] && break
  sleep 0.1
done
q "$(decide F303B-race-dec-b rejected)" >"$tmp/b" || fail "second decision errored"
wait "$pid_a" || fail "first decision errored"
[[ "$(head -n 1 "$tmp/a")" == *'"version": 1'* ]] || fail "first decision not recorded"
[[ "$(head -n 1 "$tmp/b")" == *'stale_version'* ]] || fail "second decision was not told it is outdated"
[[ "$(q "SELECT string_agg(decision, ',') FROM public.late_cancellation_decisions WHERE account_id='$account'")" == approved ]] || fail "more than one decision"
[[ "$(q "SELECT count(*) FROM public.order_cancellations WHERE account_id='$account'")" == 0 ]] || fail "unexpected cancellation"
echo "F3_03B_TWO_SESSION_DECISION_PASS"
