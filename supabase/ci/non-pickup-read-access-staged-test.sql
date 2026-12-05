-- Synthetic actor, same account / other account read isolation.
-- All changes are inside one runner-only transaction and rolled back.
\set ON_ERROR_STOP on
\echo NR03_CHECKPOINT begin
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql
\i supabase/staged/non_pickup_case_read_access_DRAFT.sql
\echo NR03_CHECKPOINT draft_schema_ready
CREATE TEMP TABLE nr_read_ids(k TEXT PRIMARY KEY, v UUID NOT NULL);
DO $$
DECLARE v_kind TEXT; u UUID;
BEGIN
  FOREACH v_kind IN ARRAY ARRAY['logi','sup','viewer','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users(id,email) VALUES(u,'nr-read-'||v_kind||'@example.invalid');
    INSERT INTO nr_read_ids(k,v) VALUES (v_kind,u);
  END LOOP;
  INSERT INTO nr_read_ids SELECT 'acc',account_id FROM public.profiles
    WHERE user_id=(SELECT v FROM nr_read_ids WHERE k='sup');
  INSERT INTO nr_read_ids SELECT 'other',account_id FROM public.profiles
    WHERE user_id=(SELECT v FROM nr_read_ids WHERE k='foreign');
  UPDATE public.profiles SET account_id=(SELECT v FROM nr_read_ids WHERE k='acc'),
    account_role='agent' WHERE user_id=(SELECT v FROM nr_read_ids WHERE k='logi');
  UPDATE public.profiles SET account_id=(SELECT v FROM nr_read_ids WHERE k='acc'),
    account_role='viewer' WHERE user_id=(SELECT v FROM nr_read_ids WHERE k='viewer');
  UPDATE public.profiles SET operational_role='supervisor'
    WHERE user_id IN ((SELECT v FROM nr_read_ids WHERE k='sup'),(SELECT v FROM nr_read_ids WHERE k='foreign'));
  UPDATE public.profiles SET operational_role='logistics'
    WHERE user_id IN ((SELECT v FROM nr_read_ids WHERE k='logi'),(SELECT v FROM nr_read_ids WHERE k='viewer'));
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
    SELECT v,TRUE,TRUE FROM nr_read_ids WHERE k IN ('acc','other')
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled=TRUE;
  INSERT INTO public.non_pickup_case_settings(account_id,enabled)
    SELECT v,TRUE FROM nr_read_ids WHERE k IN ('acc','other');
  INSERT INTO public.non_pickup_cases
    (account_id,order_id,identifier_version,destination_episode,arrival_date,arrival_basis,management_status)
  SELECT v,gen_random_uuid(),1,1,'2026-07-02','calendar_date','in_review'
    FROM nr_read_ids WHERE k IN ('acc','other');
  INSERT INTO public.non_pickup_case_events
    (account_id,case_id,version,action,from_status,to_status,actor_user_id,actor_area,reason)
  SELECT c.account_id,c.id,1,'opened',NULL,'in_review',
     CASE WHEN c.account_id=(SELECT v FROM nr_read_ids WHERE k='acc')
        THEN (SELECT v FROM nr_read_ids WHERE k='logi')
        ELSE (SELECT v FROM nr_read_ids WHERE k='foreign') END,
    'logistics','synthetic'
    FROM public.non_pickup_cases c;
END; $$;
\echo NR03_CHECKPOINT synthetic_users_cases_events_ready
CREATE FUNCTION pg_temp.nr_id(name TEXT) RETURNS UUID LANGUAGE sql AS $$
  SELECT v FROM nr_read_ids WHERE k=name
$$;
CREATE FUNCTION pg_temp.nr_as_actor(name TEXT, expected INTEGER)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE n INTEGER; e INTEGER;
BEGIN
  PERFORM set_config('request.jwt.claim.sub',pg_temp.nr_id(name)::text,TRUE);
  PERFORM set_config('request.jwt.claims',json_build_object('sub',pg_temp.nr_id(name),'role','authenticated')::text,TRUE);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.non_pickup_cases;
  SELECT count(*) INTO e FROM public.non_pickup_case_events;
  RESET ROLE;
  IF n<>expected OR e<>expected THEN
    RAISE EXCEPTION 'access mismatch for %: cases=% events=% expected=%',name,n,e,expected;
  END IF;
END; $$;
-- Three independently reportable CI stages with the SAME fixtures and ROLLBACK.
-- This isolates setup vs allowed-reader vs denied-reader failures.
SELECT (:'NR_STAGE' = 'allowed') AS test_allowed \gset
\if :test_allowed
SELECT pg_temp.nr_as_actor('logi',1);
SELECT pg_temp.nr_as_actor('sup',1);
SELECT pg_temp.nr_as_actor('foreign',1);
\endif
SELECT (:'NR_STAGE' = 'denied') AS test_denied \gset
\if :test_denied
SELECT pg_temp.nr_as_actor('viewer',0);
\endif
\if :test_denied
DO $$
BEGIN
  IF has_table_privilege('authenticated','public.non_pickup_cases','INSERT') OR
     has_table_privilege('authenticated','public.non_pickup_cases','UPDATE') OR
     has_table_privilege('authenticated','public.non_pickup_cases','DELETE') OR
     has_table_privilege('authenticated','public.non_pickup_case_events','INSERT') OR
     has_table_privilege('authenticated','public.non_pickup_case_events','UPDATE') OR
     has_table_privilege('authenticated','public.non_pickup_case_events','DELETE') OR
     has_table_privilege('authenticated','public.non_pickup_case_requests','SELECT') OR
     has_table_privilege('anon','public.non_pickup_cases','SELECT') OR
     has_function_privilege('anon','public.non_pickup_read_access(uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'browser role has unexpected read/write privilege';
  END IF;
END; $$;
UPDATE public.non_pickup_case_settings SET enabled=FALSE WHERE account_id=pg_temp.nr_id('acc');
SELECT pg_temp.nr_as_actor('logi',0);
SELECT pg_temp.nr_as_actor('sup',0);
\endif
\echo NR03_CHECKPOINT checks_complete_before_rollback
ROLLBACK;
DO $$
BEGIN
  IF to_regclass('public.non_pickup_cases') IS NOT NULL
    OR to_regclass('public.non_pickup_case_events') IS NOT NULL
    OR to_regprocedure('public.non_pickup_read_access(uuid)') IS NOT NULL THEN
    RAISE EXCEPTION 'NR03 read access DRAFT did not roll back';
  END IF;
END; $$;
\echo NR03_CHECKPOINT rollback_verified
SELECT 'F3_NR03_READ_ACCESS_RLS_PASS' AS result;
