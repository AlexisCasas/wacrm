#!/usr/bin/env bash
# Fase 3 · F3-03A: real races between INDEPENDENT PostgreSQL sessions: two requests, a request against the existing cancellation, and a request
# against a delivery. Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "LATE_CANCELLATION_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c3a000-0000-4000-8000-000000000001"
o1="f3c3a000-0000-4000-8000-0000000000a1"
o2="f3c3a000-0000-4000-8000-0000000000a2"
o3="f3c3a000-0000-4000-8000-0000000000a3"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','lc-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE);
   INSERT INTO public.late_cancellation_settings (account_id, requests_enabled) VALUES ('$account', TRUE)"

shipped() { # order key
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','LC race','900000000','Prod',1,10,'Lima','Seller','Seller','LC-RACE-$2','held');
     INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, next_poll_at, created_by)
       VALUES ('$1','$account','12345678','AB12','in_transit','active', now(), '$sup')"
}
ask() { echo "SELECT public.request_late_cancellation('$account','$sup','$1','$2','race')::text"; }
requests() { q "SELECT count(*) FROM public.late_cancellation_requests WHERE order_id='$1'"; }
incidents() { q "SELECT count(*) FROM public.logistics_incidents WHERE account_id='$account' AND subject_id='$1' AND type_code='AUD-12'"; }

# race NAME SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock, then both must end without error.
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="lc_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='lc_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="lc_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='lc_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped and both sessions ended"
}

field() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) ->> '$2'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

shipped "$o1" one
race two_requests "$(ask race-1a "$o1")" "$(ask race-1b "$o1")"
expect "first request is created" "$(field a created)" "true"
expect "second one finds it open" "$(field b reason)" "already_open"
expect "one request" "$(requests "$o1")" "1"
expect "one incident" "$(incidents "$o1")" "1"

shipped "$o2" two
cancel="SELECT public.cancel_order_confirmation('$account','$sup','$o2','race')::text"
race cancel_then_request "$cancel" "$(ask race-2 "$o2")"
expect "the existing cancellation is applied" "$(field a changed)" "true"
expect "the request waits and is refused" "$(field b reason)" "order_cancelled"
expect "no request for a cancelled order" "$(requests "$o2")" "0"

shipped "$o3" three
delivered="SELECT public.apply_shipment_poll('$account','$o3',NULL,1,now(),now(),'cron','ok',200,10,'delivered','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,now())::text"
race delivery_then_request "$delivered" "$(ask race-3 "$o3")"
expect "the delivery is applied" "$(field a applied)" "true"
expect "the request waits and is refused" "$(field b reason)" "order_closed"
expect "no incident for a delivered order" "$(incidents "$o3")" "0"

echo "LATE_CANCELLATION_CONCURRENCY=PASS"
