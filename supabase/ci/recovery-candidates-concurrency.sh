#!/usr/bin/env bash
# Fase 3 · F3-04A: real races between INDEPENDENT PostgreSQL sessions: two identifications of the same order, an identification against the existing
# cancellation, and an identification against a delivery. Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase
# Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "RECOVERY_CANDIDATES_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c4a000-0000-4000-8000-000000000001"
o1="f3c4a000-0000-4000-8000-0000000000a1"
o2="f3c4a000-0000-4000-8000-0000000000a2"
o3="f3c4a000-0000-4000-8000-0000000000a3"
now_ts="2026-07-18T14:00:00Z"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','rc-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_payment_settings (account_id, order_payments_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE);
   INSERT INTO public.recovery_candidate_settings (account_id, identification_enabled) VALUES ('$account', TRUE)"

# one Shalom answer through the REAL function the poller uses: order, status, instant, raw, destination date (SQL expression)
poll() {
  echo "SELECT (public.apply_shipment_poll('$account','$1',NULL,1,'$3'::timestamptz,'$3'::timestamptz,'cron','ok',200,10,'$2','$4'::jsonb,'h',$5,NULL,FALSE,NULL,'$3'::timestamptz)->>'applied')"
}
# a Shalom shipment at the destination since 2026-07-02 and answered on the due day: eligible on 2026-07-18
shipped() { # order key
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','RC race','900000000','Prod',1,10,'Lima','Seller','Seller','RC-RACE-$2','held');
     INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
       VALUES ('$1','$account','12345678','AB12','$sup')"
  [[ "$(q "$(poll "$1" at_destination 2026-07-02T15:30:00Z '{"destino_fecha":"2026-07-02T15:00:00Z"}' "'2026-07-02T15:00:00Z'::timestamptz")")" == "true" ]] || fail "$2: arrival not applied"
  [[ "$(q "$(poll "$1" at_destination 2026-07-18T13:00:00Z '{}' "NULL")")" == "true" ]] || fail "$2: answer not applied"
}
ident() { echo "SELECT public.identify_recovery_candidates('$account','$sup','$1','$now_ts')::text"; }
rows() { q "SELECT count(*) FROM public.recovery_candidates WHERE order_id='$1'"; }

# race NAME SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock, then both must end without error.
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="rc_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='rc_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="rc_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='rc_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped and both sessions ended"
}

# a field of the first line one session printed, by jsonb path
fieldp() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) #>> '{$2}'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

shipped "$o1" one
race two_identifications "$(ident "$o1")" "$(ident "$o1")"
expect "the first creates the candidate" "$(fieldp a candidates,0,created)" "true"
expect "the second finds the same one" "$(fieldp b candidates,0,created)" "false"
expect "one candidate" "$(rows "$o1")" "1"

shipped "$o2" two
cancel="SELECT public.cancel_order_confirmation('$account','$sup','$o2','race')::text"
race cancel_then_identification "$cancel" "$(ident "$o2")"
expect "the existing cancellation is applied" "$(fieldp a changed)" "true"
expect "the identification waits and finds it cancelled" "$(fieldp b excluded,no_pickup)" "cancelled"
expect "no candidate for a cancelled order" "$(rows "$o2")" "0"

shipped "$o3" three
delivered="SELECT public.apply_shipment_poll('$account','$o3',NULL,1,'2026-07-18T13:30:00Z'::timestamptz,'2026-07-18T13:30:00Z'::timestamptz,'cron','ok',200,10,'delivered','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,'2026-07-18T13:30:00Z'::timestamptz)::text"
race delivery_then_identification "$delivered" "$(ident "$o3")"
expect "the delivery is applied" "$(fieldp a applied)" "true"
expect "the identification waits and finds it picked up" "$(fieldp b excluded,no_pickup)" "picked_up"
expect "no candidate for a delivered order" "$(rows "$o3")" "0"

expect "no cancellation came from an identification" "$(q "SELECT count(*) FROM public.order_cancellations WHERE account_id='$account'")" "1"
echo "RECOVERY_CANDIDATES_CONCURRENCY=PASS"
