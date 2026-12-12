#!/usr/bin/env bash
# Fase 3 · F3-02A isolation (T9): real races between INDEPENDENT PostgreSQL sessions: repair against repair, and repair against the capture trigger.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "SHALOM_ARRIVAL_CAPTURE_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c30000-0000-4000-8000-000000000001"
o1="f3c30000-0000-4000-8000-0000000000a1"
o2="f3c30000-0000-4000-8000-0000000000a2"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','ac-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE)"

# race NAME SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock, then both must end without error.
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="ac_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='ac_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="ac_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='ac_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped and both sessions ended"
}

expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }
arrivals() { q "SELECT count(*) FROM public.order_shipment_arrivals WHERE order_id='$1'"; }
failures() { q "SELECT count(*) FROM public.order_shipment_arrival_capture_failures WHERE order_id='$1'"; }

# A shipment at destination whose arrival capture FAILED (forced 23514, so the failure is recorded). The forcing constraint is dropped afterwards so
# a repair can succeed. Inserted directly: the AFTER INSERT trigger is the capture under test.
missing() { # order key
  q "ALTER TABLE public.order_shipment_arrivals ADD CONSTRAINT zz_force CHECK (date_raw IS DISTINCT FROM 'FORCE23') NOT VALID;
     INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
       VALUES ('$1','$account','AC race','900000000','Prod',1,10,'Lima','Seller','Seller','AC-RACE-$2','held');
     INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode,
                                         destination_entered_at, destination_entered_source, last_raw, last_success_at, created_by)
       VALUES ('$1','$account','12345678','AB12','at_destination','active',1, date_trunc('second', now() - interval '3 days'),'shalom',
               jsonb_build_object('destino_fecha','FORCE23'), now(), '$sup');
     ALTER TABLE public.order_shipment_arrivals DROP CONSTRAINT zz_force"
}

repair="SELECT public.repair_arrival_captures('$account')::text"

missing "$o1" one
expect "the forced failure was recorded and the shipment kept" "$(arrivals "$o1"):$(failures "$o1")" "0:1"
race repair_vs_repair "$repair" "$repair"
ra="$(head -n1 "$tmp/a")"; rb="$(head -n1 "$tmp/b")"
expect "exactly one of the two repairs created the arrival" "$((ra + rb))" "1"
expect "one arrival" "$(arrivals "$o1")" "1"
expect "the failure evidence is kept" "$(failures "$o1")" "1"

# a real UPDATE (the capture trigger fires on the column list) against a repair in flight
missing "$o2" two
touch="UPDATE public.order_shipments SET destination_entered_at = destination_entered_at WHERE order_id = '$o2'"
race repair_vs_capture "$repair" "$touch"
expect "one arrival, whoever got there first" "$(arrivals "$o2")" "1"
expect "the capture that waited recorded no additional failure" "$(failures "$o2")" "1"

echo "SHALOM_ARRIVAL_CAPTURE_CONCURRENCY=PASS"
