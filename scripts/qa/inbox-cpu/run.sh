#!/usr/bin/env bash
# Disposable database only (synthetic data). Measures the Inbox list query under the production policy and under the candidates,
# checks that every user sees exactly the same rows, and checks isolation/permissions. Prints RESULT lines; exits non-zero on any FAIL.
set -uo pipefail
case "$DB_URL" in *127.0.0.1*|*localhost*) ;; *) echo "refusing: not a local database"; exit 2 ;; esac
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

QUERY="select c.*, row_to_json(x.*)::jsonb as contact from public.conversations c inner join lateral (select ct.*, coalesce(tg.t, '[]'::jsonb) as contact_tags from public.contacts ct left join lateral (select json_agg(row_to_json(t))::jsonb t from (select row_to_json(g.*)::jsonb as tags from public.contact_tags cta left join lateral (select tg_.* from public.tags tg_ where tg_.id = cta.tag_id limit 1) g on true where cta.contact_id = ct.id limit 10) t) tg on true where ct.blocked = false and ct.id = c.contact_id limit 1) x on true where c.account_id = '%ACC%' order by c.last_message_at desc, c.id asc limit 1000 offset 0"
as_user() { # uid sql -> runs inside a rolled-back transaction as that authenticated user
  printf "begin; select set_config('request.jwt.claims', json_build_object('sub','%s','role','authenticated')::text, true); set local role authenticated; %s; rollback;" "$1" "$2" | psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1 2>&1
}
bench() { # label uid acc -> median execution ms of 5 runs; keeps the last plan
  local label=$1 uid=$2 acc=$3 t=() i out
  for i in 1 2 3 4 5; do
    out=$(as_user "$uid" "explain (analyze, buffers) ${QUERY//%ACC%/$acc}")
    echo "$out" > "$OUT/plan-$label.txt"
    t+=("$(echo "$out" | sed -n 's/^ *Execution Time: \([0-9.]*\) ms/\1/p')")
  done
  printf '%s\n' "${t[@]}" | sort -n | sed -n 3p
}
visible() { as_user "$1" "select count(*) || ' ' || coalesce(md5(string_agg(id::text, ',' order by id)), '-') from public.conversations" | tail -1; }

apply() { psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 -f "$1" > /dev/null; }
variant() { case $1 in base) apply $D/rollback-1b.sql; apply $D/rollback-1c.sql ;; 1b) apply $D/candidate-1b.sql; apply $D/rollback-1c.sql ;; 1c) apply $D/rollback-1b.sql; apply $D/candidate-1c.sql ;; both) apply $D/candidate-1b.sql; apply $D/candidate-1c.sql ;; esac; q "analyze conversations" ; }

apply $D/candidate-1c.sql; apply $D/rollback-1c.sql   # create helpers once, leave production policy in place
USERS="supervisor:1 commercial:2 logistics:3 norole:4 viewer_supervisor:7 accountB:5 accountC:6"
declare -A BASEV
for v in base 1b 1c both; do
  variant $v
  echo "== variant $v"
  for u in $USERS; do
    name=${u%%:*}; n=${u##*:}; acc=$A; [ $name = accountB ] && acc=$B; [ $name = accountC ] && acc=$C
    ms=$(bench "$v-$name" "$(U $n)" "$acc"); rows=$(visible "$(U $n)")
    echo "RESULT bench variant=$v user=$name median_ms=$ms visible=$rows"
    case "$rows" in [0-9]*" "*) ;; *) fail "unreadable result $v/$name: $rows" ;; esac
    case "$ms" in [0-9]*) ;; *) fail "no timing $v/$name" ;; esac
    if [ $v = base ]; then BASEV[$name]="$rows"; else [ "${BASEV[$name]}" = "$rows" ] && true || fail "equivalence $v/$name: ${BASEV[$name]} vs $rows"; fi
  done
done
expect() { local n=$1 want=$2; local got; got=$(visible "$(U $3)" | cut -d' ' -f1); [ "$got" = "$want" ] && pass "expected rows $n=$want" || fail "expected rows $n: want $want got $got"; }
variant base; expect supervisor 33657 1; expect logistics 1701 3; expect norole 0 4; expect viewer_supervisor 33657 7
c=$(visible "$(U 2)" | cut -d' ' -f1); [ "$c" = 32006 ] && pass "commercial sees the 32006 not routed only to logistics (33657 - 1651)" || fail "commercial sees $c, expected 32006"
[ $fails -eq 0 ] && pass "every user sees exactly the same conversations (count and id hash) under all variants"
variant base

# ---- security / isolation
variant 1c
x=$(as_user "$(U 5)" "select count(*) from public.conversations where account_id='$A'" | tail -1); [ "$x" = 0 ] && pass "account B user sees 0 rows of account A" || fail "cross-account leak B->A: $x"
x=$(as_user "$(U 2)" "select count(*) from public.conversations where account_id='$B'" | tail -1); [ "$x" = 0 ] && pass "account A commercial sees 0 rows of account B" || fail "cross-account leak A->B: $x"
x=$(as_user "$(U 4)" "select count(*) from public.conversations" | tail -1); [ "$x" = 0 ] && pass "user without operational area sees 0 (flag on)" || fail "no-area user sees $x"
x=$(printf "begin; set local role anon; select count(*) from public.conversations; rollback;" | psql "$DB_URL" -X -qAt 2>&1 | tail -1); echo "anon: $x"; case "$x" in 0|*"permission denied"*) pass "anon sees nothing" ;; *) fail "anon sees $x" ;; esac
x=$(printf "begin; set local role anon; select count(*) from internal_rls.conv_accounts('all'); rollback;" | psql "$DB_URL" -X -qAt 2>&1); echo "$x" | grep -qi 'permission denied' && pass "anon cannot execute the helpers" || fail "anon helper access: $x"
x=$(as_user "$(U 2)" "select count(*) from internal_rls.conv_ids_routed(array['logistics','shared'])" | tail -1); echo "commercial calling helper directly returns: $x (internal schema; not exposed by the API)"
grep -n '^schemas' supabase/config.toml | head -1 | grep -q 'internal_rls' && fail "internal_rls exposed by the API" || pass "internal_rls is not an API-exposed schema"
x=$(as_user "$(U 1)" "select count(*) from public.conversation_routing" | tail -1); echo "supervisor sees routing rows: $x (policy of conversation_routing unchanged)"
variant base

# ---- write cost of the index (superuser, rolled back): update last_message_at on 5000 rows
wc() { for i in 1 2 3; do printf "begin; explain (analyze) update public.conversations set last_message_at = now() where id in (select id from public.conversations where account_id='$A' order by id limit 5000); rollback;" | psql "$DB_URL" -X -qAt | sed -n 's/^ *Execution Time: \([0-9.]*\) ms/\1/p'; done | sort -n | sed -n 2p; }
w0=$(wc); apply $D/candidate-1b.sql; w1=$(wc); apply $D/rollback-1b.sql
echo "RESULT write-cost update of 5000 last_message_at: without index ${w0} ms, with index ${w1} ms"
s=$(date +%s%N); apply $D/candidate-1b.sql; e=$(date +%s%N); echo "RESULT index build (non-concurrent, 47k rows): $(( (e-s)/1000000 )) ms, size $(q "select pg_size_pretty(pg_relation_size('public.conversations_account_last_message_idx'))")"; apply $D/rollback-1b.sql
echo "RESULT fails=$fails"; exit $fails
