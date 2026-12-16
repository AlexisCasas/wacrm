#!/usr/bin/env bash
# ROS-09A: two independent sessions claim the same contact at once; exactly one may get the request. Disposable database only.
# Usage: flow-deferred-destination-concurrency.sh <db-url>
set -euo pipefail
DB=${1:?db url}
run() { psql "$DB" -X -At -v ON_ERROR_STOP=1 "$@"; }

ids=$(run <<'SQL'
DO $$
DECLARE u uuid := gen_random_uuid(); acct uuid; ct uuid; cv uuid; ficha uuid; dest uuid; src uuid;
BEGIN
  INSERT INTO auth.users(id, email) VALUES (u, 'ros09a-race-' || u || '@example.test');
  SELECT id INTO acct FROM public.accounts WHERE owner_user_id = u;
  IF acct IS NULL THEN INSERT INTO public.accounts(name, owner_user_id) VALUES ('ros09a-race', u) RETURNING id INTO acct; END IF;
  INSERT INTO public.contacts(account_id, user_id, phone, name) VALUES (acct, u, '+51900000002', 'race') RETURNING id INTO ct;
  INSERT INTO public.conversations(account_id, user_id, contact_id) VALUES (acct, u, ct) RETURNING id INTO cv;
  INSERT INTO public.flows(account_id, user_id, name, status, trigger_type) VALUES (acct, u, 'race-ficha', 'active', 'keyword') RETURNING id INTO ficha;
  INSERT INTO public.flows(account_id, user_id, name, status, trigger_type) VALUES (acct, u, 'race-dest', 'active', 'keyword') RETURNING id INTO dest;
  INSERT INTO public.flow_deferred_destination_settings(account_id, enabled, product_field_id, destination_field_id) VALUES (acct, true, gen_random_uuid(), gen_random_uuid());
  INSERT INTO public.flow_runs(flow_id, account_id, user_id, contact_id, conversation_id, status, end_reason) VALUES (ficha, acct, u, ct, cv, 'completed', 'end_node') RETURNING id INTO src;
  INSERT INTO public.flow_deferred_destinations(account_id, contact_id, conversation_id, source_run_id, source_message_id, target_flow_id) VALUES (acct, ct, cv, src, 'wamid.race', dest);
  PERFORM set_config('qa.ids', acct || ' ' || ct || ' ' || u, false);
END $$;
SELECT current_setting('qa.ids');
SQL
)
read -r ACCT CT OWNER <<<"$(printf '%s\n' "$ids" | tail -1)"
cleanup() { run -c "delete from public.accounts where id='$ACCT'" -c "delete from auth.users where id='$OWNER'" >/dev/null 2>&1 || true; }
trap cleanup EXIT

tmp=$(mktemp -d)
# A holds its transaction (and the advisory lock) open while B tries.
run -c "begin" -c "select count(*) from public.flow_deferred_destination_claim('$ACCT','$CT')" -c "select pg_sleep(2)" -c "commit" >"$tmp/a" &
sleep 0.5
run -c "select count(*) from public.flow_deferred_destination_claim('$ACCT','$CT')" >"$tmp/b"
wait
A=$(grep -E '^[0-9]+$' "$tmp/a" | head -1); B=$(cat "$tmp/b")
[ "$((A + B))" = 1 ] || { echo "FAIL: claims A=$A B=$B"; exit 1; }
echo "ROS09A_RACE: PASS (A=$A B=$B)"
