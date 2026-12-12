#!/usr/bin/env bash
# Fase 3 · F3-01A: real races between INDEPENDENT PostgreSQL sessions on the logistics incident functions.
# Disposable local Supabase ONLY (GitHub Actions). Never point this at a VPS or at Supabase Cloud. Synthetic data only.
set -euo pipefail

fail() { echo "LOGISTICS_INCIDENTS_CONCURRENCY=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null 2>&1 || fail "psql missing"
status_env="$(supabase status -o env)"
db_url="$(printf '%s\n' "$status_env" | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
[[ -n "$db_url" && "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "local DB only"

sup="f3a00000-0000-4000-8000-000000000001"
sup2="f3a00000-0000-4000-8000-000000000002"
order="f3a00000-0000-4000-8000-0000000000aa"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

q() { psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$1"; }

q "INSERT INTO auth.users (id, email) VALUES ('$sup','inc-race-a@example.invalid'), ('$sup2','inc-race-b@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ -n "$account" ]] || fail "no fixture"
# Two statements for the second supervisor: moving a profile to another account clears its operational_role
# (trigger clear_operational_role_on_account_change), so the area can only be set after the move.
q "UPDATE public.profiles SET account_id='$account', account_role='agent' WHERE user_id='$sup2';
   UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup2';
   UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
   INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES ('$account', TRUE, TRUE)
     ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
   INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES ('$account', TRUE);
   INSERT INTO public.order_confirmations (id, account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
     VALUES ('$order','$account','Race','900000000','Prod',1,10,'Lima','Seller','Seller','INC-RACE','held')"
enabled="$(q "SELECT count(*) FROM public.profiles WHERE user_id IN ('$sup','$sup2') AND account_id='$account' AND operational_role='supervisor' AND account_role IN ('owner','admin','agent')")"
[[ "$enabled" == "2" ]] || fail "fixture: $enabled of 2 supervisors enabled in the account"
echo "PASS both supervisors enabled in the same account"

create_sql() { # actor request_key type
  echo "SELECT public.create_logistics_incident('$account','$1','$2','$3','order','$order')::text"
}

# race NAME SQL_A SQL_B: A runs inside an open transaction and keeps its locks; B starts while A holds them, must WAIT, then sees A committed.
# Results land in $tmp/a and $tmp/b (one JSON line each).
race() {
  local name="$1" a="$2" b="$3" waited=0
  PGAPPNAME="race_a_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
  local pid_a=$!
  for _ in $(seq 1 100); do
    [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='race_a_$name' AND wait_event='PgSleep'")" == "1" ]] && break
    sleep 0.1
  done
  PGAPPNAME="race_b_$name" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$b" >"$tmp/b" &
  local pid_b=$!
  for _ in $(seq 1 30); do
    if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='race_b_$name' AND wait_event_type='Lock'")" == "1" ]]; then waited=1; break; fi
    sleep 0.1
  done
  wait "$pid_a" || fail "$name: session A errored"
  wait "$pid_b" || fail "$name: session B errored"
  [[ "$waited" == "1" ]] || fail "$name: session B did not overlap with A, the race was not exercised"
}

field() { q "SELECT (\$j\$$(head -n1 "$tmp/$1")\$j\$::jsonb) ->> '$2'"; }
expect() { [[ "$2" == "$3" ]] || fail "$1: got [$2] expected [$3]"; echo "PASS $1"; }

# 1. same cause, two different request keys -> one incident
race create_cause "$(create_sql "$sup" race-c1 AUD-04)" "$(create_sql "$sup2" race-c2 AUD-04)"
expect "first creator creates" "$(field a created)" "true"
expect "second creator finds the active one" "$(field b created)" "false"
expect "both point to the same incident" "$(field a incident_id)" "$(field b incident_id)"
incident="$(field a incident_id)"
expect "exactly one incident and one event" "$(q "SELECT (SELECT count(*) FROM public.logistics_incidents WHERE account_id='$account' AND type_code='AUD-04') || ':' || (SELECT count(*) FROM public.logistics_incident_events WHERE incident_id='$incident')")" "1:1"

# 2. the same request key twice at once (double click / retry) -> one effect, one replay
race same_key "$(create_sql "$sup" race-same AUD-05)" "$(create_sql "$sup" race-same AUD-05)"
expect "original call creates" "$(field a created)" "true"
expect "concurrent retry is a replay" "$(field b replayed)" "true"
expect "one incident for the retried key" "$(q "SELECT count(*) FROM public.logistics_incidents WHERE account_id='$account' AND type_code='AUD-05'")" "1"

# 3. two supervisors assign the same version -> one wins, the other is stale
race assign \
  "SELECT public.assign_logistics_incident('$account','$sup','race-a1','$incident',1,'$sup')::text" \
  "SELECT public.assign_logistics_incident('$account','$sup2','race-a2','$incident',1,'$sup2')::text"
expect "first assignment wins" "$(field a ok)" "true"
expect "second is stale" "$(field b reason)" "stale_version"

# 4. two resolutions of the same version -> one wins
race resolve \
  "SELECT public.resolve_logistics_incident('$account','$sup','race-r1','$incident',2,'first')::text" \
  "SELECT public.resolve_logistics_incident('$account','$sup2','race-r2','$incident',2,'second')::text"
expect "first resolution wins" "$(field a ok)" "true"
expect "second is stale" "$(field b reason)" "stale_version"
expect "stored resolution is the winner's" "$(q "SELECT resolution FROM public.logistics_incidents WHERE id='$incident'")" "first"

# 5. a new detection against a reopening of the resolved one -> never two active
race reopen_vs_create \
  "$(create_sql "$sup" race-c3 AUD-04)" \
  "SELECT public.reopen_logistics_incident('$account','$sup2','race-o1','$incident',3,'came back','[{\"kind\":\"note\",\"note\":\"synthetic\"}]')::text"
expect "new incident created" "$(field a created)" "true"
expect "reopen refused over the new one" "$(field b reason)" "active_duplicate"
expect "one active incident" "$(q "SELECT count(*) FROM public.logistics_incidents WHERE account_id='$account' AND type_code='AUD-04' AND status <> 'resolved'")" "1"

echo "LOGISTICS_INCIDENTS_CONCURRENCY=PASS"
# The synthetic rows stay in the disposable CI database: incident history cannot be deleted by design.
