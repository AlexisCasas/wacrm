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
-- Same synthetic fixture as 02B1; no change to RLS policies.
CREATE FUNCTION pg_temp.run_inbox_scope(p_phase text,p_account uuid,p_trials int)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE c record; trial int; predicate text; source text; core text; q text; plan json; ids uuid[];
BEGIN
  FOR c IN SELECT * FROM bench_cases ORDER BY label LOOP
    predicate := CASE WHEN c.branch='contact' THEN format('(ct.name ILIKE %L OR ct.wa_username ILIKE %L OR ct.phone ILIKE %L)',c.pattern,c.pattern,c.pattern)
      ELSE format('v.last_message_text ILIKE %L',c.pattern) END;
    source := 'public.contacts ct';
    IF p_phase LIKE '%_split%' AND c.branch='contact' THEN
      source := format('(SELECT id FROM public.contacts WHERE account_id=%L AND blocked=false AND name ILIKE %L UNION SELECT id FROM public.contacts WHERE account_id=%L AND blocked=false AND wa_username ILIKE %L UNION SELECT id FROM public.contacts WHERE account_id=%L AND blocked=false AND phone ILIKE %L) matches JOIN public.contacts ct ON ct.id=matches.id',p_account,c.pattern,p_account,c.pattern,p_account,c.pattern);
      predicate := 'true';
    END IF;
    core := format('FROM public.conversations v JOIN (%s) ON ct.id=v.contact_id WHERE v.account_id=%L AND ct.blocked=false AND %s',source,p_account,predicate);
    -- For the plain contact source use a normal join (not a parenthesized bare relation).
    IF source='public.contacts ct' THEN
      core := format('FROM public.conversations v JOIN public.contacts ct ON ct.id=v.contact_id WHERE v.account_id=%L AND ct.blocked=false AND %s',p_account,predicate);
    END IF;
    IF p_phase NOT LIKE '%_baseline' THEN core := core||format(' AND ct.account_id=%L',p_account); END IF;
    core := core||format(' ORDER BY v.last_message_at DESC,v.id ASC LIMIT 1000 OFFSET %s',c.page_offset);
    q := 'SELECT v.id,to_jsonb(v) AS row_data,to_jsonb(ct) || jsonb_build_object(''tags'',coalesce((SELECT jsonb_agg(to_jsonb(t)) FROM public.contact_tags x JOIN public.tags t ON t.id=x.tag_id WHERE x.contact_id=ct.id),''[]''::jsonb)) AS contact_data '||core;
    EXECUTE 'SELECT coalesce(array_agg(id),ARRAY[]::uuid[]) FROM ('||q||') z' INTO ids;
    FOR trial IN 1..p_trials LOOP
      EXECUTE 'EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) '||q INTO plan;
      INSERT INTO bench_results VALUES(p_phase,c.label,trial,(plan->0->>'Execution Time')::numeric,
        coalesce((plan->0->'Plan'->>'Shared Hit Blocks')::bigint,0),
        coalesce((plan->0->'Plan'->>'Shared Read Blocks')::bigint,0),ids);
      IF trial=1 THEN RAISE NOTICE 'PLAN % % %',p_phase,c.label,plan; END IF;
    END LOOP;
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.run_inbox_scope(text,uuid,int) TO authenticated;
CREATE FUNCTION pg_temp.assert_visible(p_account uuid,p_foreign uuid,p_expected bigint)
RETURNS void LANGUAGE plpgsql SECURITY INVOKER AS $$
DECLARE n bigint;
BEGIN
  IF current_user <> 'authenticated' THEN RAISE EXCEPTION 'expected authenticated role'; END IF;
  SELECT count(*) INTO n FROM conversations WHERE account_id=p_account;
  IF n<>p_expected THEN RAISE EXCEPTION 'visible rows %, expected %',n,p_expected; END IF;
  IF EXISTS (SELECT 1 FROM conversations WHERE account_id=p_foreign) OR EXISTS (SELECT 1 FROM contacts WHERE account_id=p_foreign) THEN
    RAISE EXCEPTION 'foreign tenant visible';
  END IF;
END $$;
GRANT EXECUTE ON FUNCTION pg_temp.assert_visible(uuid,uuid,bigint) TO authenticated;
SELECT set_config('request.jwt.claim.sub', :'bench_user',true);
SELECT set_config('request.jwt.claims',json_build_object('sub',:'bench_user','role','authenticated')::text,true);
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_visible(:'bench_account',:'foreign_account',20000);
SELECT pg_temp.run_inbox_scope('off_baseline', :'bench_account',3);
SELECT pg_temp.run_inbox_scope('off_scope', :'bench_account',3);
SELECT pg_temp.run_inbox_scope('off_split', :'bench_account',3);
RESET ROLE;
-- Diagnostic control ONLY: local postgres with explicit tenant predicates on
-- identical synthetic data, flag OFF. Not a proposed production query or RPC.
SELECT pg_temp.run_inbox_scope('off_control', :'bench_account',3);
-- Re-evaluate candidate indexes with the explicit scope/split variants.
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;
DO $$
DECLARE s text;
BEGIN
 SELECT n.nspname INTO STRICT s FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname='pg_trgm';
 EXECUTE format('CREATE INDEX qa_scope_name_trgm ON public.contacts USING gin(name %I.gin_trgm_ops) WHERE blocked=false',s);
 EXECUTE format('CREATE INDEX qa_scope_username_trgm ON public.contacts USING gin(wa_username %I.gin_trgm_ops) WHERE blocked=false',s);
 EXECUTE format('CREATE INDEX qa_scope_phone_trgm ON public.contacts USING gin(phone %I.gin_trgm_ops) WHERE blocked=false',s);
 EXECUTE format('CREATE INDEX qa_scope_text_trgm ON public.conversations USING gin(last_message_text %I.gin_trgm_ops)',s);
END $$;
ANALYZE contacts,conversations;
SET LOCAL ROLE authenticated;
SELECT pg_temp.run_inbox_scope('off_scope_indexed', :'bench_account',3);
SELECT pg_temp.run_inbox_scope('off_split_indexed', :'bench_account',3);
RESET ROLE;
-- Exercise the real operational-stage policy with explicit routing fixtures.
INSERT INTO order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
VALUES (:'bench_account',true,true)
ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=true;
INSERT INTO conversation_routing(conversation_id,account_id,stage)
SELECT conversation_id,account_id,CASE WHEN i%4=1 THEN 'logistics' WHEN i%4=2 THEN 'shared' ELSE 'commercial' END
FROM bench_seed WHERE label='a'
ON CONFLICT(conversation_id) DO UPDATE SET stage=excluded.stage;
SET CONSTRAINTS ALL IMMEDIATE;
ANALYZE conversation_routing;
UPDATE profiles SET operational_role='commercial' WHERE user_id=:'bench_user' AND account_id=:'bench_account';
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_visible(:'bench_account',:'foreign_account',15000);
SELECT pg_temp.run_inbox_scope('commercial_baseline', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('commercial_scope', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('commercial_split', :'bench_account',1);
RESET ROLE;
UPDATE profiles SET operational_role='logistics' WHERE user_id=:'bench_user' AND account_id=:'bench_account';
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_visible(:'bench_account',:'foreign_account',10000);
SELECT pg_temp.run_inbox_scope('logistics_baseline', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('logistics_scope', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('logistics_split', :'bench_account',1);
RESET ROLE;
UPDATE profiles SET operational_role='supervisor' WHERE user_id=:'bench_user' AND account_id=:'bench_account';
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_visible(:'bench_account',:'foreign_account',20000);
SELECT pg_temp.run_inbox_scope('supervisor_baseline', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('supervisor_scope', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('supervisor_split', :'bench_account',1);
RESET ROLE;
UPDATE profiles SET operational_role=NULL WHERE user_id=:'bench_user' AND account_id=:'bench_account';
SET LOCAL ROLE authenticated;
SELECT pg_temp.assert_visible(:'bench_account',:'foreign_account',0);
SELECT pg_temp.run_inbox_scope('none_baseline', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('none_scope', :'bench_account',1);
SELECT pg_temp.run_inbox_scope('none_split', :'bench_account',1);
RESET ROLE;
SELECT phase,label,count(*) trials,cardinality(ids) rows,
 round(percentile_cont(0.5) WITHIN GROUP(ORDER BY ms)::numeric,2) median_ms,
 round(max(ms),2) max_ms,max(shared_hit) hit_blocks,max(shared_read) read_blocks
FROM bench_results GROUP BY phase,label,ids ORDER BY label,phase;
DO $$
BEGIN
 IF (SELECT count(*) FROM bench_results)<>300 THEN RAISE EXCEPTION 'incomplete benchmark'; END IF;
 IF EXISTS (SELECT 1 FROM bench_results c JOIN bench_results b ON b.phase=split_part(c.phase,'_',1)||'_baseline' AND b.label=c.label AND b.trial=c.trial WHERE c.ids IS DISTINCT FROM b.ids) THEN
   RAISE EXCEPTION 'candidate changed ordered result IDs';
 END IF;
 IF EXISTS (SELECT 1 FROM bench_results r CROSS JOIN LATERAL unnest(r.ids) x(id) JOIN bench_seed s ON s.conversation_id=x.id
    WHERE s.label<>'a' OR (s.i%1000=1 AND s.i%2000=1)
       OR (r.phase LIKE 'commercial_%' AND s.i%4=1)
       OR (r.phase LIKE 'logistics_%' AND s.i%4 NOT IN (1,2))
       OR r.phase LIKE 'none_%') THEN RAISE EXCEPTION 'unauthorized conversation in result'; END IF;
 RAISE NOTICE 'INBOX_STAB_02B2_SCOPE_BENCHMARK=PASS (equivalence and evidence only)';
END $$;
ROLLBACK;
