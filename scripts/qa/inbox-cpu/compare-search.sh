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


# Add deterministic search fixtures (no production data). Keep the existing role
# and tenant distribution, with blocked contacts and uneven search selectivity.
q "with r as (select id, row_number() over(order by id) n from contacts where account_id='$A') update contacts c set name=case when r.n%97=0 then 'QA rare zebra' when r.n%4=0 then 'Ana QA comun' else c.name end, blocked=(r.n%113=0) from r where c.id=r.id"
q "with r as (select id, row_number() over(order by id) n from conversations where account_id='$A') update conversations c set last_message_text=case when r.n%97=0 then 'QA rare zebra' when r.n%4=0 then 'Ana QA comun' else 'Hola cliente QA' end from r where c.id=r.id"
q "analyze contacts; analyze conversations"
# Compare deployed policy, index alone, policy alone, both, then exact rollback.
# The index here is the same column definition as 1B (non-concurrent for the
# comparison only); the independent job rehearses its concurrent DDL.
QUERY="select c.*, row_to_json(x.*)::jsonb as contact from public.conversations c inner join lateral (select ct.*, coalesce(tg.t, '[]'::jsonb) as contact_tags from public.contacts ct left join lateral (select json_agg(row_to_json(t))::jsonb t from (select row_to_json(g.*)::jsonb as tags from public.contact_tags cta left join lateral (select tg_.* from public.tags tg_ where tg_.id=cta.tag_id limit 1) g on true where cta.contact_id=ct.id limit 10) t) tg on true where ct.blocked=false and ct.id=c.contact_id %CONTACT% limit 1) x on true where c.account_id='%ACC%' %MESSAGE% order by c.last_message_at desc,c.id asc limit 1000 offset %OFFSET%"
as_user() { printf "begin; select set_config('request.jwt.claims',json_build_object('sub','%s','role','authenticated')::text,true); set local role authenticated; set local statement_timeout='8s'; %s; rollback;" "$1" "$2" | psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1; }
apply() { psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 -f "$D/$1" >/dev/null; }
variant() {
 case "$1" in
 base|rollback) apply rollback-1b.sql; apply rollback-1c.sql ;;
 1b) apply candidate-1b.sql; apply rollback-1c.sql ;;
 1c) apply rollback-1b.sql; apply candidate-1c.sql ;;
 both) apply candidate-1b.sql; apply candidate-1c.sql ;;
 esac
 q "analyze conversations" >/dev/null
}
declare -A BASE
measure() {
 local v=$1 role=$2 uid=$3 key=$4 sql=$5 out ms i sig
 # Preserve full ordered payload digest, not just total visibility.
 sig=$(as_user "$uid" "select count(*) || ':' || coalesce(md5(string_agg(row_to_json(t)::text, ',' order by ord)), '-') from (select s.*,row_number() over () ord from ($sql) s) t" | tail -1)
 [[ "$sig" =~ ^[0-9]+:([0-9a-f]{32}|-)$ ]] || { echo "RESULT FAIL invalid signature $v/$role/$key"; exit 1; }
 if [ "$v" = base ]; then BASE["$role/$key"]=$sig; else
   [ "$sig" = "${BASE[$role/$key]}" ] || { echo "RESULT FAIL different payload $v/$role/$key"; exit 1; }
 fi
 local times=()
 for i in 1 2 3; do
   out=$(as_user "$uid" "explain (analyze,buffers) $sql")
   printf '%s\n' "$out" > "$OUT/plan-$v-$role-$key-$i.txt"
   ms=$(printf '%s\n' "$out" | sed -n 's/^ *Execution Time: \([0-9.]*\) ms/\1/p')
   [[ "$ms" =~ ^[0-9]+([.][0-9]+)?$ ]] || exit 1
   times+=("$ms")
 done
 echo "RESULT variant=$v role=$role query=$key median_ms=$(printf '%s\n' "${times[@]}" | sort -n | sed -n 2p) max_ms=$(printf '%s\n' "${times[@]}" | sort -n | tail -1) rows_hash=$sig"
}
make_query() { local sql=$QUERY; sql=${sql//%ACC%/$1}; sql=${sql//%CONTACT%/$2}; sql=${sql//%MESSAGE%/$3}; sql=${sql//%OFFSET%/$4}; printf '%s' "$sql"; }
# Ensure base policy matches the published reference before any ALTER.
expr=$(q "select regexp_replace(qual,'[[:space:]()]','','g') from pg_policies where schemaname='public' and tablename='conversations' and policyname='conversations_select'")
[ "$expr" = 'is_account_memberaccount_idANDconversation_operational_accessaccount_id,id' ] || { echo "RESULT FAIL unexpected baseline policy: $expr"; exit 1; }
for v in base 1b 1c both rollback; do
 variant "$v"
 for spec in supervisor:1 commercial:2 logistics:3 norole:4 viewer:7 accountB:5 accountC:6; do
  role=${spec%%:*}; uid=$(U "${spec##*:}"); acc=$A; [ "$role" != accountB ] || acc=$B; [ "$role" != accountC ] || acc=$C
  # All roles: full visible set and default list, both search branches.
  measure "$v" "$role" "$uid" visible "select id from public.conversations order by id"
  measure "$v" "$role" "$uid" list "$(make_query "$acc" '' '' 0)"
  measure "$v" "$role" "$uid" contact-common "$(make_query "$acc" "and (ct.name ilike '%ana%' or ct.wa_username ilike '%ana%' or ct.phone ilike '%ana%')" '' 0)"
  measure "$v" "$role" "$uid" message-common "$(make_query "$acc" '' "and c.last_message_text ilike '%ana%'" 0)"
  measure "$v" "$role" "$uid" status-count "select count(*) from public.conversations where account_id='$acc' and status='open'"
  measure "$v" "$role" "$uid" unread "select id,unread_count from public.conversations where account_id='$acc' order by id limit 1000"
  if [ "$role" = supervisor ] || [ "$role" = logistics ]; then
   for term in a an ana zebra qanohit; do
    measure "$v" "$role" "$uid" "contact-$term" "$(make_query "$acc" "and (ct.name ilike '%$term%' or ct.wa_username ilike '%$term%' or ct.phone ilike '%$term%')" '' 0)"
    measure "$v" "$role" "$uid" "message-$term" "$(make_query "$acc" '' "and c.last_message_text ilike '%$term%'" 0)"
   done
   measure "$v" "$role" "$uid" contact-page2 "$(make_query "$acc" "and ct.name ilike '%cliente%'" '' 1000)"
   measure "$v" "$role" "$uid" phone-fragment "$(make_query "$acc" "and ct.phone ilike '%000001%'" '' 0)"
   id=$(q "select id from conversations where account_id='$acc' order by id limit 1")
   measure "$v" "$role" "$uid" point-read "select id from public.conversations where id='$id'"
  fi
 done
 for spec in "5:$A" "2:$B"; do
  [ "$(as_user "$(U "${spec%%:*}")" "select count(*) from public.conversations where account_id='${spec#*:}'" | tail -1)" = 0 ] || { echo "RESULT FAIL cross-account"; exit 1; }
 done
 echo "RESULT PASS variant=$v equivalence and cross-account"
done
# API exposure and grants: helper schema remains outside API. This is not a
# substitute for checking production PostgREST config or Realtime behavior.
[ "$(q "select has_schema_privilege('anon','internal_rls','USAGE')")" = f ]
[ "$(q "select has_function_privilege('anon','internal_rls.conv_accounts(text)','EXECUTE')")" = f ]
[ "$(q "select has_function_privilege('anon','internal_rls.conv_ids_routed(text[])','EXECUTE')")" = f ]
[ "$(q "select count(*) from pg_indexes where schemaname='public' and indexname='conversations_account_last_message_idx'")" = 0 ]
echo "PERF01B_SEARCH_COMPARISON=PASS"
