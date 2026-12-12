#!/usr/bin/env bash
# Two independent PostgreSQL sessions on runner-only disposable Supabase.
set -euo pipefail
fail() { echo "F3_NR02_RACE=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null || fail "psql unavailable"
command -v jq >/dev/null || fail "jq unavailable"
db_url="$(supabase status -o env | awk -F= '$1=="DB_URL" {gsub(/"/,"",$2);print $2}')"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "remote DB refused"
q() { psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sup="$(q 'SELECT gen_random_uuid()')"
logi="$(q 'SELECT gen_random_uuid()')"
q "INSERT INTO auth.users(id,email) VALUES ('$sup','nr02-race-sup@example.invalid'),('$logi','nr02-race-logistics@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$sup'")"
[[ "$account" =~ ^[0-9a-f-]{36}$ ]] || fail "synthetic account missing"
q "UPDATE public.profiles SET account_id='$account',account_role='agent' WHERE user_id='$logi';
UPDATE public.profiles SET operational_role='supervisor' WHERE user_id='$sup';
UPDATE public.profiles SET operational_role='logistics' WHERE user_id='$logi';
INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
VALUES ('$account',TRUE,TRUE)
ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=TRUE;
INSERT INTO public.non_pickup_case_settings(account_id,enabled) VALUES ('$account',TRUE)"
new_case() {
local n="$1" contact conv order
contact="$(q 'SELECT gen_random_uuid()')"; conv="$(q 'SELECT gen_random_uuid()')"; order="$(q 'SELECT gen_random_uuid()')"
q "INSERT INTO public.contacts(id,user_id,account_id,phone,name) VALUES ('$contact','$sup','$account','5199966000$n','race');
INSERT INTO public.conversations(id,user_id,account_id,contact_id) VALUES ('$conv','$sup','$account','$contact');
INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
VALUES ('$order','$account','$conv','race','900000000','item',1,10,'Lima','s','s','NR-race-$n','held')"
q "INSERT INTO public.non_pickup_cases(account_id,order_id,guide_hash,guide_masked,arrival_date,arrival_basis)
VALUES ('$account','$order','racehash000$n','***','2026-07-02','calendar_date') RETURNING id"
}
one="$(new_case 1 | tail -n1)"
two="$(new_case 2 | tail -n1)"
[[ "$one" =~ ^[0-9a-f-]{36}$ && "$two" =~ ^[0-9a-f-]{36}$ ]] || fail "bad case fixture"
action() {
printf "SELECT public.apply_non_pickup_case_action('%s','%s','%s','%s',1,'%s','operator reviewed case',%s)::text" "$account" "$1" "$2" "$3" "$4" "${5:-NULL}"
}
race() {
local name="$1" a="$2" b="$3" waited=0 started=0 pid_a pid_b
PGAPPNAME="nr02_a_$name" psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 >"$tmp/a" <<SQL &
BEGIN;
$a;
\o /dev/null
SELECT pg_sleep(4);
COMMIT;
SQL
pid_a=$!
for _ in $(seq 1 100); do
if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='nr02_a_$name' AND wait_event='PgSleep'")" == 1 ]]; then started=1; break; fi
sleep 0.1
done
[[ "$started" == 1 ]] || fail "$name first transaction not held"
PGAPPNAME="nr02_b_$name" psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$b" >"$tmp/b" &
pid_b=$!
for _ in $(seq 1 35); do
if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='nr02_b_$name' AND wait_event_type='Lock'")" == 1 ]]; then waited=1; break; fi
sleep 0.1
done
wait "$pid_a" || fail "$name writer A failed"
wait "$pid_b" || fail "$name writer B failed"
[[ "$waited" == 1 ]] || fail "$name did not actually overlap"
echo "PASS $name concurrent lock"
}
field() { jq -r --arg key "$2" '.[$key] // empty' <"$tmp/$1"; }
assert() { [[ "$2" == "$3" ]] || fail "$1 wanted $3 got $2"; }
race stale "$(action "$logi" "$one" nr02-race-a1 mark_offered)" "$(action "$sup" "$one" nr02-race-b1 refer "'$logi'")"
assert "first offer" "$(field a status)" offered
assert "second stale" "$(field b reason)" stale_version
assert "one write" "$(q "SELECT count(*) FROM public.non_pickup_case_events WHERE case_id='$one'")" 1
assert "case version" "$(q "SELECT row_version FROM public.non_pickup_cases WHERE id='$one'")" 2
race replay "$(action "$logi" "$two" nr02-race-same mark_offered)" "$(action "$logi" "$two" nr02-race-same mark_offered)"
assert "first changed" "$(field a changed)" true
assert "retry replayed" "$(field b replayed)" true
assert "one event" "$(q "SELECT count(*) FROM public.non_pickup_case_events WHERE case_id='$two'")" 1
assert "one request" "$(q "SELECT count(*) FROM public.non_pickup_case_requests WHERE case_id='$two'")" 1
echo "F3_NR02_RACE=PASS (runner-only synthetic data)"
