#!/usr/bin/env bash
# FLOW-LANES-01: real races between INDEPENDENT sessions (mode change / delete vs. a run entering a lane), then the rollback conditions.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "FLOW_LANES_01_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
url="$(bash scripts/qa/voucher-drafts/db-url.sh)"
[[ "$url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
q() { psql "$url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

user="f1a9e000-0000-4000-8000-000000000001"; flow="f1a9e000-0000-4000-8000-000000000002"; contact="f1a9e000-0000-4000-8000-000000000003"
q "INSERT INTO auth.users (id, email) VALUES ('$user','lanes-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$user'")"
q "INSERT INTO flows (id, user_id, account_id, name, status, trigger_type) VALUES ('$flow','$user','$account','race','draft','manual');
   INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES ('$contact','$user','$account','+10000000009','race')"

enter="INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status, lane) VALUES ('$flow','$user','$account','$contact','active','follow_up')"
off="UPDATE account_flow_followup_settings SET mode='off' WHERE account_id='$account'"
del="DELETE FROM account_flow_followup_settings WHERE account_id='$account'"
drain="UPDATE account_flow_followup_settings SET mode='draining' WHERE account_id='$account'"
reset() {
  q "DELETE FROM flow_runs WHERE account_id='$account';
     INSERT INTO account_flow_followup_settings (account_id, mode) VALUES ('$account','on') ON CONFLICT (account_id) DO UPDATE SET mode='on'"
}

# race <name> <first statement, holds its transaction 4s> <second statement, must be seen WAITING> <ok|refused>
race() {
  local name="$1" first="$2" second="$3" want="$4" pid got waited=no
  PGAPPNAME=lanes-first psql "$url" -X -q -v ON_ERROR_STOP=1 -c "BEGIN; $first; SELECT pg_sleep(4); COMMIT;" >"$tmp/first" 2>&1 &
  pid=$!
  for _ in $(seq 1 50); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='lanes-first' AND wait_event='PgSleep'")" == 1 ]] && break
    sleep 0.1
  done
  PGAPPNAME=lanes-second psql "$url" -X -q -v ON_ERROR_STOP=1 -c "$second" >"$tmp/second" 2>&1 &
  local second_pid=$!
  for _ in $(seq 1 30); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='lanes-second' AND wait_event_type='Lock'")" == 1 ]] && { waited=yes; break; }
    sleep 0.1
  done
  if wait "$second_pid"; then got=ok; else got=refused; fi
  wait "$pid" || fail "$name: first session failed: $(cat "$tmp/first")"
  [[ "$waited" == yes ]] || fail "$name: sessions did not overlap"
  [[ "$got" == "$want" ]] || fail "$name: second session $got, want $want: $(cat "$tmp/second")"
  echo "RACE_PASS $name"
}

reset; race "enter-then-off"    "$enter" "$off"   refused
reset; race "off-then-enter"    "$off"   "$enter" refused
reset; race "enter-then-delete" "$enter" "$del"   refused
reset; race "delete-then-enter" "$del"   "$enter" refused
reset; race "enter-then-drain"  "$enter" "$drain" ok
reset; race "drain-then-enter"  "$drain" "$enter" refused
reset; q "UPDATE flow_runs SET status='completed' WHERE account_id='$account'; $enter; UPDATE flow_runs SET status='completed' WHERE account_id='$account'"
race "reactivate-then-off" "UPDATE flow_runs SET status='active' WHERE account_id='$account'" "$off" refused

reset
if q "BEGIN ISOLATION LEVEL REPEATABLE READ; $off; COMMIT" >"$tmp/rr" 2>&1; then fail "repeatable read switch-off accepted"; fi
grep -q flow_followup_needs_read_committed "$tmp/rr" || fail "repeatable read: unexpected error"

# rollback conditions
rollback() { psql "$url" -X -q -v ON_ERROR_STOP=1 -f supabase/release/flow-lanes-01-rollback.sql >"$tmp/rb" 2>&1; }
refused_with() { if rollback; then fail "rollback accepted: $1"; fi; grep -q "$1" "$tmp/rb" || fail "rollback: expected '$1', got $(cat "$tmp/rb")"; }
q "$enter"
refused_with "active non-main runs exist"
q "$drain; UPDATE flow_runs SET status='completed' WHERE account_id='$account'"
refused_with "an account is not off"
q "$off"
old="CREATE UNIQUE INDEX idx_one_active_run_per_contact ON public.flow_runs (account_id, contact_id) WHERE status = 'active'"
q "DROP INDEX public.idx_one_active_run_per_contact"
refused_with "recreate idx_one_active_run_per_contact first"
# an incompatible state (two active runs) makes the old index impossible to recreate: that IS the verification
q "INSERT INTO account_flow_followup_settings (account_id, mode) VALUES ('$account','on') ON CONFLICT (account_id) DO UPDATE SET mode='on';
   UPDATE flow_runs SET status='active' WHERE account_id='$account'; INSERT INTO flow_runs (flow_id, user_id, account_id, contact_id, status) VALUES ('$flow','$user','$account','$contact','active')"
if q "$old" >"$tmp/idx" 2>&1; then fail "old index recreated over two active runs"; fi
q "$drain; UPDATE flow_runs SET status='completed' WHERE account_id='$account' AND lane <> 'main'; $off; $old"
q "DELETE FROM flow_runs WHERE account_id='$account'"
rollback || fail "rollback of a drained database failed: $(cat "$tmp/rb")"
[[ "$(q "SELECT count(*) FROM information_schema.columns WHERE table_name='flow_runs' AND column_name='lane'")" == 0 ]] || fail "lane column left"
psql "$url" -X -q -v ON_ERROR_STOP=1 -f supabase/migrations/20270209000000_flow_run_lanes_foundation.sql >/dev/null
q "DELETE FROM auth.users WHERE id='$user'" >/dev/null 2>&1 || true
echo "FLOW_LANES_01_CONCURRENCY=PASS"
