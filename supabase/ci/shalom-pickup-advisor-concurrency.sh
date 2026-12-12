#!/usr/bin/env bash
# Fase 3 · F3-02B: real races between INDEPENDENT PostgreSQL sessions: two runs, and a delivery arriving while a run decides.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "SHALOM_PICKUP_ADVISOR_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3c2b000-0000-4000-8000-000000000001"
adv="f3c2b000-0000-4000-8000-000000000002"
o1="f3c2b000-0000-4000-8000-0000000000a1"
o2="f3c2b000-0000-4000-8000-0000000000a2"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','adv-race-sup@example.invalid'), ('$adv','adv-race-seller@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET account_id='$account', account_role='agent' WHERE user_id='$adv'"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   UPDATE public.profiles SET operational_role='commercial' WHERE user_id='$adv';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES ('$account', TRUE);
   INSERT INTO public.shalom_pickup_advisor_settings (account_id, enabled, notify_from) VALUES ('$account', TRUE, '2020-01-01T00:00:00Z')"

# an order of the advisor whose shipment Shalom dated at destination 30 days ago and confirmed still waiting just now
waiting() { # order key
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, seller_user_id, confirmed_by_name, request_key, delivery_status)
       SELECT '$1','$account','ADV race','900000000','Prod',1,10,'Lima', c.name, c.user_id, 'Seller','ADV-RACE-$2','held'
         FROM public.order_seller_candidates('$account') c WHERE c.user_id = '$adv';
     INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode,
                                         destination_entered_at, destination_entered_source, last_raw, last_success_at, next_poll_at, created_by)
       VALUES ('$1','$account','12345678','AB12','at_destination','active',1, date_trunc('second', now() - interval '30 days'),'shalom',
               jsonb_build_object('destino_fecha', to_char(date_trunc('second', now() - interval '30 days') AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')),
               now(), now(), '$sup')"
}
notify="SELECT public.run_shalom_pickup_advisor_notices('$account')::text"
notices() { q "SELECT count(*) FROM public.notifications WHERE account_id='$account' AND type='shalom_pickup_advisor'"; }

# race NAME SQL_A SQL_B: A keeps its transaction (and locks) open; B must be seen WAITING on a lock, then both must end without error.
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="adv_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='adv_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="adv_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='adv_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped and both sessions ended"
}

field() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) ->> '$2'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

waiting "$o1" one
race two_runs "$notify" "$notify"
expect "first run notifies" "$(field a sent)" "1"
expect "second run notifies nothing" "$(field b sent)" "0"
expect "one notification" "$(notices)" "1"

# the shipment is delivered while the run is deciding: the run waits for the tracking lock and reads again
waiting "$o2" two
delivered="SELECT public.apply_shipment_poll('$account','$o2',NULL,1,now(),now(),'cron','ok',200,10,'delivered','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,now())::text"
race delivery_then_run "$delivered" "$notify"
expect "the delivery is applied" "$(field a applied)" "true"
expect "the run notifies nothing" "$(field b sent)" "0"
expect "still one notification" "$(notices)" "1"

echo "SHALOM_PICKUP_ADVISOR_CONCURRENCY=PASS"
