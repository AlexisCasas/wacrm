#!/usr/bin/env bash
# F3-04B draft concurrency, two INDEPENDENT sessions, synthetic runner-only DB.
# Expected: B waits on the unique held-reservation index, then fails 23505.
# This is NOT a live reservation API and must never run on VPS/production.
set -euo pipefail
fail() { echo "F3_04B_RESERVATION_RACE=FAIL ($1)" >&2; exit 1; }
command -v psql >/dev/null || fail "psql missing"
db_url="$(supabase status -o env | awk -F= '$1 == "DB_URL" {gsub(/"/,"",$2);print $2}')"
[[ "$db_url" == postgresql://postgres:*@127.0.0.1:*/* ]] || fail "non-loopback DB forbidden"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
q() { psql "$db_url" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }

# No separate product, financial or shipment writes. Test only additive draft.
psql "$db_url" -X -q -v ON_ERROR_STOP=1 -f supabase/staged/recovered_physical_reservations_DRAFT.sql
actor="$(q "SELECT gen_random_uuid()")"
q "INSERT INTO auth.users(id,email) VALUES ('$actor','f304b-race@example.invalid')"
account="$(q "SELECT account_id FROM public.profiles WHERE user_id='$actor'")"
[[ "$account" =~ ^[a-f0-9-]{36}$ ]] || fail "synthetic account missing"
candidate="$(q "SELECT gen_random_uuid()")"
unit="$(q "SELECT gen_random_uuid()")"
order="$(q "SELECT gen_random_uuid()")"
contact="$(q "SELECT gen_random_uuid()")"
conv="$(q "SELECT gen_random_uuid()")"
q "INSERT INTO public.contacts(id,user_id,account_id,phone,name)
     VALUES('$contact','$actor','$account','51901777045','F304B race');
   INSERT INTO public.conversations(id,user_id,account_id,contact_id)
     VALUES('$conv','$actor','$account','$contact');
   INSERT INTO public.order_confirmations
     (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
      seller_name,confirmed_by_name,request_key,delivery_status)
     VALUES('$order','$account','$conv','F304B race','900000045','Synthetic item',1,10,
            'Lima','Synthetic','Synthetic','F304B-race-order','held');
   INSERT INTO public.recovery_candidates(
     id,account_id,order_id,shipment_id,identifier_version,destination_episode,
     guide_hash,guide_masked,reason,location,rules_version,evidence,blockers,
     status,identified_by,identified_by_name,identified_by_role,identified_at)
     VALUES('$candidate','$account','$order',gen_random_uuid(),1,1,repeat('a',64),
       '***45','no_pickup','at_destination',1,'{}'::jsonb,
       ARRAY['business_rules_pending']::text[],'identified','$actor','Synthetic',
       'logistics',clock_timestamp());
   INSERT INTO public.recovered_physical_units
     (id,account_id,original_candidate_id,original_order_id,external_unit_key,
      physically_verified_quantity,custody_status,receipt_reference)
     VALUES('$unit','$account','$candidate','$order','f304b-race-unit',1,
       'at_warehouse',gen_random_uuid())"

hold() {
  printf "INSERT INTO public.recovery_reservations (account_id,physical_unit_id,operation_key,status,requested_by,requested_at,expires_at,reason) VALUES ('%s','%s','%s','held','%s',clock_timestamp(),clock_timestamp()+INTERVAL '1 hour','synthetic concurrency hold')" "$account" "$unit" "$1" "$actor"
}
# A holds an uncommitted unique index tuple, forcing B to block on it.
PGAPPNAME="f304b_hold_a" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt >"$tmp/a" 2>"$tmp/a_err" <<SQL &
BEGIN;
$(hold f304b-concurrent-A);
\o /dev/null
SELECT pg_sleep(5);
COMMIT;
SQL
pid_a=$!
started=0
for _ in $(seq 1 100); do
  if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='f304b_hold_a' AND wait_event='PgSleep'")" == 1 ]]; then
    started=1; break
  fi
  sleep 0.1
done
[[ "$started" == 1 ]] || fail "first transaction did not hold its lock"
PGAPPNAME="f304b_hold_b" psql "$db_url" -X -v ON_ERROR_STOP=1 -qAt -c "$(hold f304b-concurrent-B)" >"$tmp/b" 2>"$tmp/b_err" &
pid_b=$!
waited=0
for _ in $(seq 1 35); do
  if [[ "$(q "SELECT count(*) FROM pg_stat_activity WHERE application_name='f304b_hold_b' AND wait_event_type='Lock'")" == 1 ]]; then
    waited=1; break
  fi
  sleep 0.1
done
wait "$pid_a" || fail "first hold failed"
if wait "$pid_b"; then fail "second held reservation unexpectedly committed"; fi
[[ "$waited" == 1 ]] || fail "second connection did not wait for unique index lock"
grep -q 'duplicate key value violates unique constraint' "$tmp/b_err" ||
  fail "second attempt failed for a reason other than unique constraint"
[[ "$(q "SELECT count(*) FROM public.recovery_reservations WHERE account_id='$account' AND physical_unit_id='$unit' AND status='held'")" == 1 ]] ||
  fail "not exactly one held reservation"

q "UPDATE public.recovery_reservations SET status='released',released_at=clock_timestamp()
   WHERE account_id='$account' AND physical_unit_id='$unit' AND status='held'"
q "$(hold f304b-concurrent-C)"
[[ "$(q "SELECT count(*) FROM public.recovery_reservations WHERE account_id='$account' AND physical_unit_id='$unit' AND status='held'")" == 1 ]] ||
  fail "release did not allow a single new hold"
echo "F3_04B_INDEPENDENT_SESSIONS_LOCK_REJECT_RELEASE_PASS"
