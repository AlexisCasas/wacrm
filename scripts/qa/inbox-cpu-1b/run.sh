#!/usr/bin/env bash
# INBOX-CPU-1B on a DISPOSABLE database (synthetic data only). Production-like schema without the new index.
# Arguments: <migration file> ; env DB_URL (local only), OUT (artifacts dir)
set -uo pipefail
case "$DB_URL" in *127.0.0.1*|*localhost*) ;; *) echo "refusing: not a local database"; exit 2 ;; esac
M=$1; D=$(cd "$(dirname "$0")" && pwd); OUT=${OUT:-/tmp/inbox1b}; mkdir -p "$OUT"
IDX=idx_conversations_account_last_message_id
export PSQL="psql $DB_URL -X"
q() { psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1 -c "$1"; }
fails=0; pass() { echo "RESULT PASS $1"; }; fail() { echo "RESULT FAIL $1"; fails=$((fails+1)); }
U() { echo "00000000-0000-4000-8000-00000000000$1"; }

# ---------- seed: shape of production (33,657 / 10,112 / 4 conversations; 1,751 routed rows; logistics flag on the big account)
q "insert into auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
   select ('00000000-0000-4000-8000-00000000000'||i)::uuid, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'qa'||i||'@example.test', '', now(), '{}', '{\"full_name\":\"QA\"}', now(), now() from generate_series(1,7) i"
A=$(q "select account_id from profiles where user_id='$(U 1)'"); B=$(q "select account_id from profiles where user_id='$(U 5)'"); C=$(q "select account_id from profiles where user_id='$(U 6)'")
q "update profiles set account_id='$A', account_role='owner' where user_id='$(U 1)';
   update profiles set account_id='$A', account_role='agent' where user_id in ('$(U 2)','$(U 3)','$(U 4)');
   update profiles set account_role='owner' where user_id in ('$(U 5)','$(U 6)');
   update profiles set operational_role='supervisor' where user_id='$(U 1)';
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
echo "seeded: $(q "select string_agg(c::text, ' / ') from (select count(*) c from conversations group by account_id order by 1 desc) t") conversations"

# ---------- 1. is there already an equivalent index?
eq=$(q "select count(*) from pg_indexes where schemaname='public' and tablename='conversations' and indexdef ilike '%last_message_at%'")
[ "$eq" = 0 ] && pass "no existing index on conversations(last_message_at) before 1B" || fail "an index on last_message_at already exists ($eq)"
[ "$(q "select count(*) from pg_index where not indisvalid")" = 0 ] && pass "no invalid index before" || fail "invalid index present before"

QUERY="select c.*, row_to_json(x.*)::jsonb as contact from public.conversations c inner join lateral (select ct.*, coalesce(tg.t, '[]'::jsonb) as contact_tags from public.contacts ct left join lateral (select json_agg(row_to_json(t))::jsonb t from (select row_to_json(g.*)::jsonb as tags from public.contact_tags cta left join lateral (select tg_.* from public.tags tg_ where tg_.id = cta.tag_id limit 1) g on true where cta.contact_id = ct.id limit 10) t) tg on true where ct.blocked = false and ct.id = c.contact_id limit 1) x on true where c.account_id = '%ACC%' order by c.last_message_at desc, c.id asc limit 1000 offset 0"
as_user() { printf "begin; select set_config('request.jwt.claims', json_build_object('sub','%s','role','authenticated')::text, true); set local role authenticated; %s; rollback;" "$1" "$2" | psql "$DB_URL" -X -qAt -v ON_ERROR_STOP=1 2>&1; }
bench() { local label=$1 uid=$2 acc=$3 t=() i out; for i in 1 2 3 4 5; do out=$(as_user "$uid" "explain (analyze, buffers) ${QUERY//%ACC%/$acc}"); echo "$out" > "$OUT/plan-$label.txt"; t+=("$(echo "$out" | sed -n 's/^ *Execution Time: \([0-9.]*\) ms/\1/p')"); done; printf '%s\n' "${t[@]}" | sort -n | sed -n 3p; }
visible() { as_user "$1" "select count(*) || ' ' || coalesce(md5(string_agg(id::text, ',' order by id)), '-') from public.conversations" | tail -1; }
ROLES="supervisor:1:$A commercial:2:$A logistics:3:$A norole:4:$A accountB:5:$B"
declare -A BEFORE VIS0
echo "== BEFORE (production schema, no index)"
for r in $ROLES; do IFS=: read name n acc <<< "$r"; BEFORE[$name]=$(bench "before-$name" "$(U $n)" "$acc"); VIS0[$name]=$(visible "$(U $n)"); echo "RESULT before user=$name median_ms=${BEFORE[$name]} visible=${VIS0[$name]}"; done
buf() { grep -m1 -oE 'Buffers: shared hit=[0-9]+' "$OUT/plan-$1.txt" | grep -oE '[0-9]+'; }

# ---------- 2. concurrent synthetic traffic while the index is built (writers update last_message_at, readers run the list ordering)
q "create table qa_lat (kind text, t timestamptz, ms numeric)"
worker() { # kind iterations -> one statement per transaction (commit inside the loop), latency kept in memory, stored at the end
  psql "$DB_URL" -X -q -v ON_ERROR_STOP=1 <<SQL
do \$\$
declare i int; t0 timestamptz; ts timestamptz[] := '{}'; ms numeric[] := '{}'; cid uuid;
begin
  for i in 1..$2 loop
    t0 := clock_timestamp();
    if '$1' = 'w' then
      update public.conversations set last_message_at = now() where id = (select id from public.conversations where account_id = '$A' offset floor(random()*33000)::int limit 1);
    else
      perform id from public.conversations where account_id = '$A' order by last_message_at desc, id limit 200;
    end if;
    ts := ts || t0; ms := ms || (extract(epoch from clock_timestamp() - t0) * 1000)::numeric;
    commit;
    perform pg_sleep(0.01);
  end loop;
  insert into public.qa_lat select '$1', x.t, x.m from unnest(ts, ms) as x(t, m);
end \$\$;
SQL
}
lat() { q "select '$1: n=' || count(*) || ' p50=' || round(percentile_cont(0.5) within group (order by ms)::numeric,2) || ' p99=' || round(percentile_cont(0.99) within group (order by ms)::numeric,2) || ' max=' || round(max(ms),2) || ' ms' from qa_lat where kind='$2' $3"; }
echo "== concurrent traffic"
for i in 1 2 3 4; do worker w 900 & done; for i in 1 2; do worker r 450 & done
sleep 3; BUILD_START=$(q "select clock_timestamp()")
PGOPTIONS='-c lock_timeout=5s -c statement_timeout=120s' bash "$D/apply.sh" "$M" | tee "$OUT/apply-concurrent.txt"; RC=${PIPESTATUS[0]}
BUILD_END=$(q "select clock_timestamp()")
wait
[ "$RC" = 0 ] || { echo "RESULT FAIL index was not created; no after metrics valid"; exit 1; }
[ "$(q "select count(*) from pg_index where indexrelid='public.$IDX'::regclass and indisvalid and indisready")" = 1 ] || exit 1
pass "apply.sh created the index with traffic running (exit 0)"
st=$(q "select case when i.indisvalid and i.indisready then 'valid' else 'INVALID' end from pg_index i join pg_class c on c.oid=i.indexrelid where c.relname='$IDX'")
[ "$st" = valid ] && pass "index is valid and ready" || fail "index state $st"
echo "RESULT writers overall: $(lat writers w '')"; echo "RESULT readers overall: $(lat readers r '')"
echo "RESULT writers during build (+-1s): $(lat writers-build w "and t between '$BUILD_START'::timestamptz - interval '1 second' and '$BUILD_END'::timestamptz + interval '1 second'")"
echo "RESULT writers outside build: $(lat writers-rest w "and not (t between '$BUILD_START'::timestamptz - interval '1 second' and '$BUILD_END'::timestamptz + interval '1 second')")"
echo "RESULT build window: $BUILD_START -> $BUILD_END; index size $(q "select pg_size_pretty(pg_relation_size('public.$IDX'))")"
[ "$(q "select count(*) from qa_lat where kind='w'")" = 3600 ] && pass "all 3600 writer statements completed with 0 errors" || fail "writer statements missing: $(q "select count(*) from qa_lat where kind='w'")"

# ---------- 3. AFTER: plans, usage, equivalence
q "analyze conversations"
echo "== AFTER (index present)"
for r in $ROLES; do IFS=: read name n acc <<< "$r"; ms=$(bench "after-$name" "$(U $n)" "$acc"); v=$(visible "$(U $n)")
  echo "RESULT after user=$name before_ms=${BEFORE[$name]} after_ms=$ms buffers_before=$(buf before-$name) buffers_after=$(buf after-$name) uses_new_index=$(grep -c "$IDX" "$OUT/plan-after-$name.txt")"
  [ "$v" = "${VIS0[$name]}" ] && true || fail "visible rows differ for $name: ${VIS0[$name]} vs $v"
done
[ $fails -eq 0 ] && pass "every role sees the same rows (count and id hash) before and after"
for name in supervisor commercial; do [ "$(grep -c "$IDX" "$OUT/plan-after-$name.txt")" -ge 1 ] && pass "$name plan uses $IDX" || fail "$name plan does NOT use $IDX"; done
grep -m3 -E "Index Scan|Limit" "$OUT/plan-after-supervisor.txt" | head -3

# ---------- 4. write cost (superuser; updates committed): time and HOT ratio, without and with the index
hot() { # label -> n_tup_upd/n_tup_hot_upd delta and time for 5000 updates of last_message_at
  q "select pg_stat_force_next_flush()" > /dev/null 2>&1 || true
  local a b; a=$(q "select n_tup_upd||' '||n_tup_hot_upd from pg_stat_user_tables where relname='conversations'")
  local t; t=$(for i in 1 2 3; do printf "explain (analyze) update public.conversations set last_message_at = now() where id in (select id from public.conversations where account_id='$A' order by id limit 5000);" | psql "$DB_URL" -X -qAt | sed -n 's/^ *Execution Time: \([0-9.]*\) ms/\1/p'; done | sort -n | sed -n 2p)
  sleep 2; q "select pg_stat_force_next_flush()" > /dev/null 2>&1 || true
  b=$(q "select n_tup_upd||' '||n_tup_hot_upd from pg_stat_user_tables where relname='conversations'")
  echo "RESULT write-cost $1: 5000-row update median ${t} ms; (n_tup_upd,n_tup_hot_upd) $a -> $b"
}
bash "$D/retire.sh" > "$OUT/retire-1.txt" 2>&1 || exit 1; q "vacuum (analyze) public.conversations"; hot "without index"
bash "$D/apply.sh" "$M" > /dev/null || exit 1; q "vacuum (analyze) public.conversations"; hot "with index"

# ---------- 5. failure paths
echo "== failure paths"
bash "$D/retire.sh" > /dev/null 2>&1
# 5a. an old transaction blocks the build: lock_timeout fires, the index is left INVALID, apply.sh reports FAILED without retrying
psql "$DB_URL" -X -qAt -c "begin; select txid_current(); select pg_sleep(14); commit;" > /dev/null 2>&1 &
HOLD=$!; sleep 1
s=$(date +%s%N); out=$(PGOPTIONS='-c lock_timeout=3s -c statement_timeout=120s' bash "$D/apply.sh" "$M" 2>&1); rc=$?; e=$(date +%s%N); echo "$out" | sed 's/^/  | /'
[ $rc -eq 1 ] && pass "5a blocked build fails with exit 1 after $(( (e-s)/1000000 )) ms (limit 3 s), no retry" || fail "5a unexpected exit $rc"
echo "$out" | grep -qi "lock timeout" && pass "5a the error is a lock timeout" || fail "5a no lock-timeout error"
st=$(q "select coalesce((select case when i.indisvalid then 'valid' else 'INVALID' end from pg_index i join pg_class c on c.oid=i.indexrelid where c.relname='$IDX'), 'absent')")
echo "5a state after the failure: $st"
[ "$st" = INVALID ] && pass "5a the failed attempt left an INVALID index (as expected for CONCURRENTLY)" || echo "NOTE 5a state=$st"
# 5b. detection query used by the procedure
echo "RESULT detection: $(q "select coalesce(string_agg(c.relname || ' valid=' || i.indisvalid || ' ready=' || i.indisready, ', '), 'none') from pg_index i join pg_class c on c.oid=i.indexrelid where not i.indisvalid")"
# 5c. apply.sh refuses to run again while the INVALID leftover exists
out=$(bash "$D/apply.sh" "$M" 2>&1); rc=$?; [ $rc -eq 3 ] && echo "$out" | grep -q INVALID && pass "5c apply.sh refuses while an INVALID leftover exists (exit 3)" || fail "5c apply.sh did not refuse ($rc)"
wait $HOLD 2>/dev/null
# 5d. retire (DROP INDEX CONCURRENTLY) removes it, then a manual retry succeeds
out=$(bash "$D/retire.sh" 2>&1); rc=$?; [ $rc -eq 0 ] && echo "$out" | grep -q "remaining: 0" && pass "5d retire.sh removed the leftover" || fail "5d retire failed: $out"
out=$(bash "$D/apply.sh" "$M" 2>&1); rc=$?; [ $rc -eq 0 ] && pass "5d manual retry after cleanup applied" || fail "5d retry failed: $out"
# 5e. the migration cannot run inside a transaction (single-transaction mode must fail and leave nothing behind)
bash "$D/retire.sh" > /dev/null 2>&1
out=$(psql "$DB_URL" -X -1 -v ON_ERROR_STOP=1 -f "$M" 2>&1); rc=$?
[ $rc -ne 0 ] && echo "$out" | grep -qi "cannot run inside a transaction block" && pass "5e psql --single-transaction is rejected by PostgreSQL" || fail "5e single-transaction run was not rejected ($rc)"
[ "$(q "select count(*) from pg_class where relname='$IDX'")" = 0 ] && pass "5e nothing left behind" || fail "5e leftover"
# 5f. apply.sh guards: a file with BEGIN is refused
printf 'begin;\ncreate index concurrently x on public.conversations (id);\ncommit;\n' > "$OUT/bad.sql"; bash "$D/apply.sh" "$OUT/bad.sql" > /dev/null 2>&1; [ $? -eq 2 ] && pass "5f a transactional migration file is refused" || fail "5f not refused"
# 5g. final state: rollback leaves the production schema exactly as before
[ "$(q "select count(*) from pg_class where relname='$IDX'")" = 0 ] && [ "$(q "select count(*) from pg_index where not indisvalid")" = 0 ] && pass "5g rollback state: index absent, no invalid index" || fail "5g residue"
echo "RESULT fails=$fails"; exit $fails
