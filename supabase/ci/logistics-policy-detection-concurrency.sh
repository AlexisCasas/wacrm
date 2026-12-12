#!/usr/bin/env bash
# Fase 3 · F3-01B (policy rules): real races between INDEPENDENT PostgreSQL sessions.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only; the deadline is a test value.
set -euo pipefail

fail() { echo "LOGISTICS_POLICY_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3b70000-0000-4000-8000-000000000001"
o1="f3b70000-0000-4000-8000-0000000000c1"
o2="f3b70000-0000-4000-8000-0000000000c2"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','pol-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
q "UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.logistics_incident_settings (account_id, enabled, detect_from) VALUES ('$account', TRUE, '2020-01-01T00:00:00Z');
   INSERT INTO public.logistics_policy_rules (account_id, type_code, enabled, threshold_hours, approved_by_name, approval_reference)
     VALUES ('$account', 'AUD-05', TRUE, 1, 'synthetic', 'TEST-ONLY')"

order() { # id
  q "INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, confirmed_at)
     VALUES ('$1','$account','race','900000000','Prod',1,10,'Lima','Seller','Seller','race-$1','held', now() - interval '3 hours')"
}
detect="SELECT public.run_logistics_policy_detection('$account','AUD-05')::text"
active() { q "SELECT count(*) FROM public.logistics_incidents WHERE account_id='$account' AND subject_id='$1' AND status <> 'resolved'"; }

race() { # NAME SQL_A SQL_B: A keeps its transaction open; B must be seen WAITING on a lock, then both end without error.
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="pol_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='pol_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="pol_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='pol_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
  echo "PASS $name: overlapped and both sessions ended"
}
field() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) ->> '$2'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

order "$o1"
race two_detectors "$detect" "$detect"
expect "first detector creates" "$(field a created)" "1"
expect "second detector creates nothing" "$(field b created)" "0"
expect "one active incident" "$(active "$o1")" "1"

order "$o2"
race person_then_detector "SELECT public.create_logistics_incident('$account','$sup','pol-race-h2','AUD-05','order','$o2')::text" "$detect"
expect "the person creates" "$(field a created)" "true"
expect "the detector links instead of creating" "$(field b linked)" "1"
expect "one active incident for the person's cause" "$(active "$o2")" "1"

# ---- the periodic runner never overlaps and never waits ----
o3="f3b70000-0000-4000-8000-0000000000c3"
q "INSERT INTO public.logistics_policy_runner_accounts (account_id, enabled) VALUES ('$account', TRUE)"
tick="SELECT public.run_logistics_policy_rule_scheduled('$account','AUD-05')::text"

skips() { # NAME SQL_A: A keeps its transaction open; a scheduled run must come back at once saying it is already running.
  local name="$1" a="$2"
  PGAPPNAME="pol_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='pol_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  q "$tick" >"$tmp/b" || fail "$name: second runner errored"
  expect "$name: A was still open" "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='pol_a_$name' AND wait_event='PgSleep'")" "1"
  expect "$name: B did not run" "$(field b reason)" "already_running"
  wait "$pid_a" || fail "$name: session A errored"
}
order "$o3"
skips two_runners "$tick"
expect "the first runner created it" "$(field a created)" "1"
expect "one active incident after two runners" "$(active "$o3")" "1"
q "UPDATE public.logistics_policy_runner_state SET next_attempt_at = NULL WHERE account_id='$account'"
skips manual_run_vs_runner "$detect"

# ---- an existing detector run by hand while the runner reaches it: the runner steps aside ----
q "INSERT INTO public.logistics_incident_rules (account_id, type_code, enabled) VALUES ('$account', 'AUD-03', TRUE);
   UPDATE public.logistics_policy_runner_accounts SET engine_rules_enabled = TRUE WHERE account_id='$account'"
tick="SELECT public.run_logistics_policy_rule_scheduled('$account','AUD-03')::text"
skips engine_run_vs_runner "SELECT public.run_logistics_detection('$account','AUD-03')::text"

# ---- two people saving the same criterion: the second is told, nothing is overwritten ----
q "UPDATE public.profiles SET account_role='owner' WHERE user_id='$sup'"
version() { q "SELECT to_jsonb(updated_at) #>> '{}' FROM public.logistics_policy_rules WHERE account_id='$account' AND type_code='$1'"; }
save() { # TYPE HOURS EXPECTED(or NULL)
  echo "SELECT public.set_logistics_policy_rule('$account','$sup','$1',FALSE,$2,NULL,NULL,NULL,NULL,$3)::text"
}
contend() { # NAME SQL_A SQL_B: like race, but A is shorter than the 3 s lock timeout of the save function
  local name="$1" a="$2" b="$3"
  PGAPPNAME="pol_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(1.5);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='pol_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.05
  done
  q "$b" >"$tmp/b" || fail "$name: session B errored"
  wait "$pid_a" || fail "$name: session A errored"
}
v="'$(version AUD-05)'"
contend two_updates "$(save AUD-05 7 "$v")" "$(save AUD-05 9 "$v")"
expect "first save wins" "$(field a ok)" "true"
expect "second save is stale" "$(field b reason)" "stale"
expect "the stored value is the first" "$(q "SELECT threshold_hours FROM public.logistics_policy_rules WHERE account_id='$account' AND type_code='AUD-05'")" "7"
contend two_first_saves "$(save AUD-06 7 NULL)" "$(save AUD-06 9 NULL)"
expect "first insert wins" "$(field a ok)" "true"
expect "second insert is stale" "$(field b reason)" "stale"
q "UPDATE public.logistics_policy_runner_accounts SET enabled = FALSE WHERE account_id='$account'"

# leave the disposable database as found for later steps: the rule goes off
q "UPDATE public.logistics_policy_rules SET enabled = FALSE WHERE account_id='$account'"
echo "LOGISTICS_POLICY_CONCURRENCY=PASS"
