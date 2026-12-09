#!/usr/bin/env bash
# F3-03B: two independent sessions execute the same approved late cancellation at once.
# Disposable Supabase runner ONLY. Synthetic customer data only.
set -euo pipefail
fail() { echo "F3_03B_EXECUTION_RACE=FAIL ($1)" >&2; exit 1; }
db_url="$(supabase status -o env | awk -F= '$1 == "DB_URL" {gsub(/"/,"",$2);print $2}')"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "only local loopback DB allowed"
command -v psql >/dev/null || fail "missing psql"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }


actor="$(q "SELECT gen_random_uuid()")"
q "INSERT INTO auth.users(id,email) VALUES ('$actor','f303x-race@example.invalid')"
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
   INSERT INTO public.order_payment_settings(account_id,order_payments_enabled) VALUES('$account',TRUE);
   INSERT INTO public.logistics_incident_settings(account_id,enabled)
     VALUES('$account',TRUE);
   INSERT INTO public.late_cancellation_settings(account_id,requests_enabled)
     VALUES('$account',TRUE);
   INSERT INTO public.contacts(id,user_id,account_id,phone,name)
     VALUES('$contact','$actor','$account','51901777063','F303X race');
   INSERT INTO public.conversations(id,user_id,account_id,contact_id)
     VALUES('$conversation','$actor','$account','$contact');
   INSERT INTO public.order_confirmations
     (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
      seller_name,confirmed_by_name,request_key,delivery_status)
     VALUES('$order','$account','$conversation','F303X race','900000062','Synthetic item',1,10,
            'Lima','Synthetic','Synthetic','F303X-race-order','held');
   INSERT INTO public.order_documents
     (id,account_id,order_id,kind,status,association,request_key,storage_path,
      original_filename,mime_type,size_bytes,content_hash,source,uploaded_by)
     VALUES('$doc','$account','$order','voucher','pending_review','direct','F303X-race-voucher',
       'account-$account/orders/x/vouchers/$doc/v.pdf',
       'v.pdf','application/pdf',10,
       encode(sha256(convert_to('F303X-race','UTF8')),'hex'),'upload','$actor')"
request="$(q "SELECT public.request_late_cancellation('$account','$actor','F303X-race-request','$order','Synthetic cancellation')::text")"
request_id="$(printf '%s' "$request" | sed -nE 's/.*"request_id": "([0-9a-f-]{36})".*/\1/p')"
[[ "$request_id" =~ ^[a-f0-9-]{36}$ ]] || fail "request fixture missing"

q "UPDATE public.late_cancellation_settings SET decisions_enabled=TRUE, execution_enabled=TRUE WHERE account_id='$account';
   INSERT INTO public.late_cancellation_approvers(account_id,user_id,approval_reference) VALUES('$account','$actor','TEST-ONLY')"
q "SELECT public.record_late_cancellation_decision('$account','$actor','$request_id','F303X-race-decision',0,'approved','synthetic','synthetic')::text" | grep -q '"ok": true' || fail "approval fixture missing"
run() { echo "SELECT public.execute_late_cancellation('$account','$actor','$request_id','$1',1,'synthetic race')::text"; }
PGAPPNAME=f303x_a psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 >"$tmp/a" 2>"$tmp/ae" <<SQL &
BEGIN;
$(run F303X-race-exec-a);
\\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
pid_a=$!
started=0
for _ in $(seq 1 100); do
  [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='f303x_a' AND wait_event='PgSleep'")" == 1 ]] && { started=1; break; }
  sleep 0.1
done
[[ "$started" == 1 ]] || fail "first session did not hold its transaction"
PGAPPNAME=f303x_b psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$(run F303X-race-exec-b)" >"$tmp/b" 2>"$tmp/be" &
pid_b=$!
wait "$pid_a" || fail "first session error"
wait "$pid_b" || fail "second session error"
grep -q '"ok": true' "$tmp/a" || fail "first did not execute"
grep -q '"reason": "order_cancelled"' "$tmp/b" || fail "second was not told the order is cancelled"
[[ "$(q "SELECT count(*) FROM public.order_cancellations WHERE order_id='$order'")" == 1 ]] || fail "not exactly one cancellation"
[[ "$(q "SELECT count(*) FROM public.late_cancellation_executions WHERE order_id='$order'")" == 1 ]] || fail "not exactly one execution"
echo "F3_03B_EXECUTION_RACE=PASS"
