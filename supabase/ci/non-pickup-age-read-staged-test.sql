-- F3-NR-04: execute STAGED Shalom age listing only in disposable PostgreSQL.
-- No arrivals/pickup/financial/message data mutated. No runnable migration.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/20261223000000_non_pickup_age_read.sql
DO $$
DECLARE
  v_account UUID := gen_random_uuid();
  v_count INTEGER;
BEGIN
  IF to_regprocedure('public.list_non_pickup_age_candidates(uuid,text,uuid,integer)') IS NULL THEN
    RAISE EXCEPTION 'age listing function missing';
  END IF;
  IF has_function_privilege('anon',
      'public.list_non_pickup_age_candidates(uuid,text,uuid,integer)','EXECUTE')
    OR has_function_privilege('authenticated',
      'public.list_non_pickup_age_candidates(uuid,text,uuid,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'age listing exposed to browser';
  END IF;
  IF NOT has_function_privilege('service_role',
      'public.list_non_pickup_age_candidates(uuid,text,uuid,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'service role cannot read age candidates';
  END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned age data'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'review_offer',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned offers'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'abandonment_review',NULL,50);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned abandonment'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'requires_review',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned review data'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'unexpected_filter',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown filter returned data'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,51);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unbounded request returned data'; END IF;
END $$;
ROLLBACK;
DO $$
BEGIN
  IF to_regprocedure('public.list_non_pickup_age_candidates(uuid,text,uuid,integer)') IS NOT NULL THEN
    RAISE EXCEPTION 'staged age listing remained after rollback';
  END IF;
END $$;
SELECT 'F3_NR04_STAGED_AGE_SQL_PASS' AS result;
