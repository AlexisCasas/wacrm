#!/usr/bin/env bash
# FLOW-REMINDER-02 races between INDEPENDENT PostgreSQL sessions (disposable database only). Shows what is and is not guaranteed:
#  1. while a payment that completes the order is still uncommitted, the send fence (another session) still lets the reminder through: this is the
#     honest window. A send that already passed the fence is NOT cancelled and is never repeated by this layer;
#  2. once the payment commits, the fence refuses and the run is already stopped (reminder_paid);
#  3. a worker that tries to advance the run while the payment transaction holds it waits, then updates NOTHING.
# Usage: flow-reminder-race.sh <db url>. No Meta, no network.
set -euo pipefail
url="$1"
sql() { psql "$url" -X -q -At -v ON_ERROR_STOP=1 "$@"; }
U=$(sql -c "select gen_random_uuid()"); F=$(sql -c "select gen_random_uuid()"); C=$(sql -c "select gen_random_uuid()"); O=$(sql -c "select gen_random_uuid()")
sql -c "insert into auth.users (id, email) values ('$U', 'race-$U@example.invalid')"
A=$(sql -c "select account_id from profiles where user_id='$U'")
sql -c "insert into flows (id, user_id, account_id, name, status, trigger_type) values ('$F','$U','$A','R','draft','manual');
        insert into contacts (id, user_id, account_id, phone, name) values ('$C','$U','$A','+10000000099','R');
        insert into account_flow_followup_settings (account_id, mode, reminder_after_confirm) values ('$A','on',true) on conflict (account_id) do update set mode='on', reminder_after_confirm=true;
        insert into order_payment_settings (account_id, order_payments_enabled) values ('$A', true) on conflict (account_id) do update set order_payments_enabled=true;
        insert into order_confirmations (id, account_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
          values ('$O','$A','$C','T','900000000','S',1,100,'Lima','V','V','rk-$O','held');
        insert into flow_runs (flow_id, user_id, account_id, contact_id, status, lane) values ('$F','$U','$A','$C','active','reminder');"
R=$(sql -c "select id from flow_runs where contact_id='$C'")
[ "$(sql -c "select order_id::text from flow_runs where id='$R'")" = "$O" ] || { echo "FAIL: not bound"; exit 1; }
# Leave the shared disposable database as found: later steps assume no account is on and no run is active.
cleanup() { sql -c "delete from flow_runs where contact_id='$C'; delete from order_confirmations where id='$O'; delete from account_flow_followup_settings where account_id='$A'; delete from order_payment_settings where account_id='$A'; delete from contacts where id='$C'; delete from flows where id='$F'" >/dev/null 2>&1 || true; }
trap cleanup EXIT
fence() { sql -c "select flow_run_stopped_by_order('$A','$C','$R')"; }
sql -c "select stop_contact_automations_for_order('$A','$C','$U')" >/dev/null
[ "$(fence)" = f ] || { echo "FAIL: fence should allow a bound reminder with a balance"; exit 1; }

# the payment transaction: completes the order and stays open for 6 s
( psql "$url" -X -q -v ON_ERROR_STOP=1 -c "begin; update order_financials set paid_confirmed=100, financial_status='paid', paid_at=now() where order_id='$O'; select pg_sleep(6); commit;" >/dev/null ) &
payer=$!
sleep 2
[ "$(fence)" = f ] || { echo "FAIL: expected the documented window (fence open while the payment is uncommitted)"; exit 1; }
echo "window observed: fence still open while the payment is uncommitted"
start=$(date +%s)
updated=$(sql -c "with u as (update flow_runs set current_node_key='after-payment' where id='$R' and status='active' returning 1) select count(*) from u")
waited=$(( $(date +%s) - start ))
wait "$payer"
[ "$updated" = 0 ] || { echo "FAIL: a worker advanced the run after the payment ($updated rows)"; exit 1; }
[ "$waited" -ge 2 ] || { echo "FAIL: the worker did not wait for the payment transaction ($waited s)"; exit 1; }
[ "$(fence)" = t ] || { echo "FAIL: fence open after the payment committed"; exit 1; }
[ "$(sql -c "select status || ':' || end_reason from flow_runs where id='$R'")" = "paused_by_agent:reminder_paid" ] || { echo "FAIL: run not stopped"; exit 1; }
echo FLOW_REMINDER_RACE: ALL PASS
