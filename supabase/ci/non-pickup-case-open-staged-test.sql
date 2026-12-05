-- F3-NR-02: verify that the case-opening RPC compiles and stays private.
-- This test is deliberately independent of production migrations and rolls back.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql
\i supabase/staged/non_pickup_case_open_DRAFT.sql
DO $$
DECLARE
  v_account UUID := gen_random_uuid();
  v_order UUID := gen_random_uuid();
  v_actor UUID := gen_random_uuid();
BEGIN
  IF to_regprocedure('public.open_non_pickup_case(uuid,uuid,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'non-pickup case-opening function missing';
  END IF;
  IF has_function_privilege('anon','public.open_non_pickup_case(uuid,uuid,uuid,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.open_non_pickup_case(uuid,uuid,uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'case opener accidentally exposed to browser';
  END IF;
  IF NOT has_function_privilege('service_role','public.open_non_pickup_case(uuid,uuid,uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'case opener unavailable to server';
  END IF;
  BEGIN
    PERFORM public.open_non_pickup_case(v_account,v_actor,v_order,' ');
    RAISE EXCEPTION 'empty reason unexpectedly accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.open_non_pickup_case(v_account,v_actor,v_order,'QA synthetic');
    RAISE EXCEPTION 'nonmember unexpectedly allowed to open case';
  EXCEPTION WHEN SQLSTATE '42501' THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM public.non_pickup_cases)
     OR EXISTS (SELECT 1 FROM public.non_pickup_case_events) THEN
    RAISE EXCEPTION 'unauthorized request wrote a case';
  END IF;
END;
$$;
ROLLBACK;
DO $$
BEGIN
  IF to_regprocedure('public.open_non_pickup_case(uuid,uuid,uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'case-opening function survived rollback';
  END IF;
END;
$$;
SELECT 'F3_NR02_OPEN_STAGED_PASS' AS result;
