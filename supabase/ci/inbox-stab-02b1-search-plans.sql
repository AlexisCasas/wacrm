-- Disposable CI ONLY. No production data or schema changes. All changes roll back.
\set ON_ERROR_STOP on
\pset pager off
BEGIN;
SET LOCAL statement_timeout = '60s';
SET LOCAL lock_timeout = '5s';
SET LOCAL search_path = public, extensions, pg_temp;
CREATE TEMP TABLE bench_users (label text primary key, user_id uuid, account_id uuid);
DO $$
DECLARE u uuid; a uuid; k text;
BEGIN
  FOREACH k IN ARRAY ARRAY['a','b'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users(id,email) VALUES (u,'inbox-bench-'||k||'@example.invalid');
    SELECT account_id INTO STRICT a FROM profiles WHERE user_id=u;
    INSERT INTO bench_users VALUES(k,u,a);
  END LOOP;
END $$;
-- Each tenant has 20,000 conversations; common, rare, zero-hit, accent,
-- escaped wildcard and blocked cases. Distinct tenants deliberately share terms.
CREATE TEMP TABLE bench_seed AS
SELECT u.*, i, gen_random_uuid() contact_id, gen_random_uuid() conversation_id
FROM bench_users u CROSS JOIN generate_series(1,20000) i;
INSERT INTO contacts(id,user_id,account_id,phone,name,wa_username,blocked)
SELECT contact_id,user_id,account_id,'519'||lpad(i::text,8,'0'),
 CASE WHEN i%1000=1 THEN 'Raro Ñandú 50%_off'
      WHEN i%5=0 THEN 'Común campaña'
      ELSE 'Contacto sintético '||i END,
 CASE WHEN i%1000=2 THEN 'Raro Ñandú' ELSE 'usuario'||i END,
 i%1000=1 AND i%2000=1
FROM bench_seed;
INSERT INTO conversations(id,user_id,account_id,contact_id,last_message_text,last_message_at)
SELECT conversation_id,user_id,account_id,contact_id,
 CASE WHEN i%1000=3 THEN 'Raro Ñandú 50%_off'
      WHEN i%5=0 THEN 'Común campaña' ELSE 'Mensaje sintético '||i END,
 '2026-12-01T00:00:00Z'::timestamptz - make_interval(secs=>i)
FROM bench_seed;
INSERT INTO contact_tags(contact_id,tag_id)
SELECT s.contact_id, t.id FROM bench_seed s
JOIN LATERAL (SELECT id FROM tags WHERE account_id=s.account_id ORDER BY id LIMIT 1) t ON true
WHERE s.i%10=0;
-- Flush deferred FK/constraint trigger events from the synthetic seed before
-- any DDL. All constraints remain enforced; the outer transaction still rolls back.
SET CONSTRAINTS ALL IMMEDIATE;
ANALYZE contacts, conversations, contact_tags, tags;
SELECT user_id AS bench_user,account_id AS bench_account FROM bench_users WHERE label='a' \gset
SELECT account_id AS foreign_account FROM bench_users WHERE label='b' \gset
CREATE TEMP TABLE bench_cases(label text, branch text, pattern text, page_offset int);
INSERT INTO bench_cases VALUES
 ('rare-contact','contact','%Raro Ñandú%',0),
 ('rare-message','message','%Raro Ñandú%',0),
 ('common-contact-first','contact','%Común%',0),
 ('common-contact-later','contact','%Común%',1000),
 ('common-message-first','message','%Común%',0),
 ('common-message-later','message','%Común%',1000),
 ('literal-wildcards','contact','%50\%\_off%',0),
 ('phone-fragment','contact','%000123%',0),
 ('short-term','contact','%a%',0),
 ('no-match','message','%ZZZ_UNMATCHED_1986%',0);
CREATE TEMP TABLE bench_results(phase text,label text,trial int,ms numeric,shared_hit bigint,shared_read bigint,ids uuid[]);
GRANT SELECT ON bench_cases TO authenticated;
GRANT SELECT, INSERT ON bench_results TO authenticated;
-- The legacy SQL approximates the PostgREST inner embed and tag JSON hydration.
-- This is not a claim that the generated PostgREST plan is identical.
CREATE FUNCTION pg_temp.run_inbox_bench(p_phase text,p_account uuid)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE c record; trial int; predicate text; core text; q text; plan json; ids uuid[]; elapsed numeric;
BEGIN
  FOR c IN SELECT * FROM bench_cases ORDER BY label LOOP
    predicate := CASE WHEN c.branch='contact' THEN format('(ct.name ILIKE %L OR ct.wa_username ILIKE %L OR ct.phone ILIKE %L)',c.pattern,c.pattern,c.pattern)
      ELSE format('v.last_message_text ILIKE %L',c.pattern) END;
    core := format('FROM public.conversations v JOIN public.contacts ct ON ct.id=v.contact_id WHERE v.account_id=%L AND ct.blocked=false AND %s ORDER BY v.last_message_at DESC,v.id ASC LIMIT 1000 OFFSET %s',p_account,predicate,c.page_offset);
    IF p_phase='late_hydration' THEN
      q := 'WITH picked AS MATERIALIZED (SELECT v.id '||core||') SELECT v.id, to_jsonb(v) AS row_data, to_jsonb(ct) || jsonb_build_object(''tags'',coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM public.contact_tags x JOIN public.tags t ON t.id=x.tag_id WHERE x.contact_id=ct.id),''[]''::jsonb)) AS contact_data FROM picked JOIN public.conversations v ON v.id=picked.id JOIN public.contacts ct ON ct.id=v.contact_id ORDER BY v.last_message_at DESC,v.id ASC';
    ELSE
      q := 'SELECT v.id,to_jsonb(v) AS row_data,to_jsonb(ct) || jsonb_build_object(''tags'',coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM public.contact_tags x JOIN public.tags t ON t.id=x.tag_id WHERE x.contact_id=ct.id),''[]''::jsonb)) AS contact_data '||core;
    END IF;
    EXECUTE 'SELECT coalesce(array_agg(id),ARRAY[]::uuid[]) FROM ('||q||') z' INTO ids;
    FOR trial IN 1..3 LOOP
      EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '||q INTO plan;
      elapsed := (plan->0->>'Execution Time')::numeric;
      INSERT INTO bench_results VALUES(p_phase,c.label,trial,elapsed,
        coalesce((plan->0->'Plan'->>'Shared Hit Blocks')::bigint,0),
        coalesce((plan->0->'Plan'->>'Shared Read Blocks')::bigint,0),ids);
      IF trial=1 THEN RAISE NOTICE 'PLAN % % %',p_phase,c.label,plan; END IF;
    END LOOP;
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.run_inbox_bench(text,uuid) TO authenticated;
SELECT set_config('request.jwt.claim.sub', :'bench_user',true);
SELECT set_config('request.jwt.claims',json_build_object('sub',:'bench_user','role','authenticated')::text,true);
SET LOCAL ROLE authenticated;
-- Verify the actual RLS boundary rather than benchmarking as postgres.
SELECT count(*)=20000 AS own_ok FROM conversations WHERE account_id=:'bench_account' \gset
SELECT count(*)=0 AS foreign_ok FROM conversations WHERE account_id=:'foreign_account' \gset
\if :own_ok
\else
  \echo Own-account visibility mismatch
  SELECT 1/0;
\endif
\if :foreign_ok
\else
  \echo Cross-account visibility mismatch
  SELECT 1/0;
\endif
SELECT pg_temp.run_inbox_bench('baseline', :'bench_account');
RESET ROLE;
-- Candidate indexes ONLY inside this rollback transaction, not migrations.
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;
DO $$
DECLARE s text;
BEGIN
 SELECT n.nspname INTO STRICT s FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname='pg_trgm';
 EXECUTE format('CREATE INDEX qa_inbox_name_trgm ON public.contacts USING gin(name %I.gin_trgm_ops) WHERE blocked=false',s);
 EXECUTE format('CREATE INDEX qa_inbox_username_trgm ON public.contacts USING gin(wa_username %I.gin_trgm_ops) WHERE blocked=false',s);
 EXECUTE format('CREATE INDEX qa_inbox_phone_trgm ON public.contacts USING gin(phone %I.gin_trgm_ops) WHERE blocked=false',s);
 EXECUTE format('CREATE INDEX qa_inbox_last_text_trgm ON public.conversations USING gin(last_message_text %I.gin_trgm_ops)',s);
END $$;
CREATE INDEX qa_inbox_account_activity ON public.conversations(account_id,last_message_at DESC,id ASC);
ANALYZE contacts, conversations;
SET LOCAL ROLE authenticated;
SELECT pg_temp.run_inbox_bench('indexes', :'bench_account');
SELECT pg_temp.run_inbox_bench('late_hydration', :'bench_account');
RESET ROLE;
-- Report medians rather than a single lucky timing; no synthetic speedup is assumed.
SELECT phase,label,count(*) trials,cardinality(ids) rows,
 round(percentile_cont(0.5) WITHIN GROUP(ORDER BY ms)::numeric,2) median_ms,
 round(max(ms),2) max_ms, max(shared_hit) hit_blocks,max(shared_read) read_blocks
FROM bench_results GROUP BY phase,label,ids ORDER BY label,phase;
SELECT relname, pg_size_pretty(pg_relation_size(oid)) AS index_size FROM pg_class WHERE relname LIKE 'qa_inbox_%' AND relkind='i' ORDER BY relname;
DO $$
BEGIN
 IF (SELECT count(*) FROM bench_results) <> 90 THEN RAISE EXCEPTION 'incomplete benchmark'; END IF;
 IF EXISTS (SELECT 1 FROM bench_results c JOIN bench_results b USING(label,trial) WHERE b.phase='baseline' AND c.ids IS DISTINCT FROM b.ids) THEN
   RAISE EXCEPTION 'candidate changed ordered result IDs';
 END IF;
 IF NOT EXISTS (SELECT 1 FROM bench_results WHERE phase='baseline' AND label='common-contact-later' AND cardinality(ids)=1000) THEN
   RAISE EXCEPTION 'fixture does not exercise pagination';
 END IF;
 IF EXISTS (SELECT 1 FROM bench_results WHERE label='no-match' AND cardinality(ids)<>0) THEN RAISE EXCEPTION 'unexpected no-match result'; END IF;
 IF EXISTS (SELECT 1 FROM bench_results r CROSS JOIN LATERAL unnest(r.ids) AS x(id)
            JOIN bench_seed s ON s.conversation_id=x.id WHERE s.label<>'a' OR (s.i%1000=1 AND s.i%2000=1)) THEN
   RAISE EXCEPTION 'blocked or foreign conversation leaked';
 END IF;
 RAISE NOTICE 'INBOX_STAB_02B1_BENCHMARK=PASS (equivalence and evidence only, not production latency)';
END $$;
ROLLBACK;
