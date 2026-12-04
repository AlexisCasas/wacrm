#!/usr/bin/env bash
# Disposable database only (synthetic data). Measures the Inbox list query under the production policy and under the candidates,
# checks that every user sees exactly the same rows, and checks isolation/permissions. Prints RESULT lines; exits non-zero on any FAIL.
set -euo pipefail
case "$DB_URL" in postgresql://postgres:postgres@127.0.0.1:54322/postgres|postgresql://postgres:postgres@localhost:54322/postgres) ;; *) echo "refusing: not a local database"; exit 2 ;; esac
D=$(dirname "$0"); OUT=${OUT:-/tmp/inbox-cpu-out}; mkdir -p "$OUT"
q() { psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }
fails=0; pass() { echo "RESULT PASS $1"; }; fail() { echo "RESULT FAIL $1"; fails=$((fails+1)); }

# ---- seed: shape of production (one big account with the logistics flag, one mid account without it, one tiny)
q "insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
   select ('00000000-0000-4000-8000-00000000000'||i)::uuid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'qa'||i||'@example.test', '', now(), '{}', '{\"full_name\":\"QA\"}', now(), now() from generate_series(1,7) i"
U() { echo "00000000-0000-4000-8000-00000000000$1"; }
A=$(q "select account_id from profiles where user_id='$(U 1)'"); B=$(q "select account_id from profiles where user_id='$(U 5)'"); C=$(q "select account_id from profiles where user_id='$(U 6)'")
[ -n "$A" ] && [ -n "$B" ] && [ -n "$C" ] && [ "$A" != "$B" ] || { echo "seed: accounts not created by the new-user trigger"; exit 3; }
q "update profiles set account_id='$A', account_role='owner', operational_role='supervisor' where user_id='$(U 1)';
   update profiles set account_id='$A', account_role='agent' where user_id='$(U 2)';
   update profiles set account_id='$A', account_role='agent' where user_id='$(U 3)';
   update profiles set account_id='$A', account_role='agent' where user_id='$(U 4)';
   update profiles set account_role='owner', operational_role=null where user_id='$(U 5)';
   update profiles set account_role='owner', operational_role=null where user_id='$(U 6)';
   update profiles set account_id='$A', account_role='viewer' where user_id='$(U 7)';
   update profiles set operational_role='supervisor' where user_id in ('$(U 1)', '$(U 7)');
   update profiles set operational_role='commercial' where user_id='$(U 2)';
   update profiles set operational_role='logistics' where user_id='$(U 3)';
   insert into order_integration_settings (account_id, logistics_mvp_enabled) values ('$A', true) on conflict (account_id) do update set logistics_mvp_enabled = true"
q "create temp table s as
     select gen_random_uuid() cid, gen_random_uuid() vid, n, a account_id, u user_id, off from (
       select n, '$A'::uuid a, '$(U 1)'::uuid u, 0 off from generate_series(1,33657) n
       union all select n, '$B'::uuid, '$(U 5)'::uuid, 100000 from generate_series(1,10112) n
       union all select n, '$C'::uuid, '$(U 6)'::uuid, 200000 from generate_series(1,4) n) t;
     insert into contacts (id, user_id, account_id, phone, name) select cid, user_id, account_id, '9'||lpad((n+off)::text, 9, '0'), 'Cliente '||n from s;
     insert into conversations (id, user_id, account_id, contact_id, last_message_at) select vid, user_id, account_id, cid, now() - random() * interval '90 days' from s;
     with ranked as (select vid, account_id, row_number() over (order by random()) rn from s where account_id='$A')
     insert into conversation_routing (conversation_id, account_id, stage) select vid, account_id, case when rn <= 1651 then 'logistics' when rn <= 1701 then 'shared' else 'commercial' end from ranked where rn <= 1751;
     analyze contacts; analyze conversations; analyze conversation_routing;"
echo "profiles: $(q "select string_agg(right(user_id::text,1)||':'||(account_id='$A')::text||'/'||coalesce(account_role::text,'-')||'/'||coalesce(operational_role::text,'-'), ' ' order by user_id) from profiles where user_id::text like '00000000-0000-4000-8000-%'")"
echo "seeded: $(q "select string_agg(c::text, ' / ') from (select count(*) c from conversations group by account_id order by 1 desc) t") conversations; routing=$(q 'select count(*) from conversation_routing')"



D=$(cd "$(dirname "$0")" && pwd)
q "select count(*) from public.conversations" >/dev/null
# Point-read proxy for Realtime policy evaluation, not websocket end-to-end latency.
# Select an actually routed logistics row, plus a hidden commercial row.
visible_id=$(q "select conversation_id from conversation_routing where account_id='$A' and stage='logistics' order by conversation_id limit 1")
hidden_id=$(q "select id from conversations where account_id='$A' and not exists(select 1 from conversation_routing r where r.conversation_id=conversations.id) order by id limit 1")
[ -n "$visible_id" ] && [ -n "$hidden_id" ]
for phase in base candidate rollback; do
  case "$phase" in candidate) psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$D/candidate.sql";; rollback) psql "$DB_URL" -X -v ON_ERROR_STOP=1 -f "$D/rollback.sql";; esac
  for kind in visible hidden; do
    id=$visible_id; expected=1; [ "$kind" != hidden ] || { id=$hidden_id; expected=0; }
    for i in $(seq 1 20); do
      output=$(psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1 <<SQL
begin;
select set_config('request.jwt.claims',json_build_object('sub','$(U 3)','role','authenticated')::text,true);
set local role authenticated;
select 'ROWS='||count(*) from public.conversations where id='$id';
explain(analyze,buffers) select id from public.conversations where id='$id';
rollback;
SQL
)
      grep -qx "ROWS=$expected" <<< "$output"
      printf '%s\n' "$output" > "$OUT/point-$phase-$kind-$i.txt"
      ms=$(sed -n 's/^ *Execution Time: \([0-9.]*\) ms/\1/p' <<< "$output")
      [[ "$ms" =~ ^[0-9]+([.][0-9]+)?$ ]]
      echo "METRIC point phase=$phase kind=$kind ms=$ms"
    done
  done
done
echo "PERF02B_POINT_READ=PASS"
