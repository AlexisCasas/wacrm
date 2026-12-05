-- Validate action function DDL in a disposable isolated transaction.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql
\i supabase/staged/non_pickup_case_actions_DRAFT.sql
DO $$
BEGIN
  IF to_regprocedure('public.apply_non_pickup_case_action(uuid,uuid,uuid,text,integer,text,text,uuid)') IS NULL THEN
    RAISE EXCEPTION 'NR02 staged action function missing';
  END IF;
END $$;
ROLLBACK;
SELECT 'F3_NR02_ACTION_DDL_PASS' AS result;
