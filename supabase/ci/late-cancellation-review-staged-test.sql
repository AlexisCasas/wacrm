-- F3-03B additive draft-only schema test: disposable PostgreSQL, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/late_cancellation_review_notes_DRAFT.sql
\i supabase/staged/late_cancellation_review_note_rpc_DRAFT.sql
DO $$
DECLARE v_role TEXT; v_action TEXT;
BEGIN
  IF to_regclass('public.late_cancellation_review_notes') IS NULL THEN
    RAISE EXCEPTION 'F3-03B notes table not created';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.late_cancellation_review_notes'::regclass) THEN
    RAISE EXCEPTION 'F3-03B RLS disabled';
  END IF;
  IF EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public'
      AND tablename='late_cancellation_review_notes') THEN
    RAISE EXCEPTION 'F3-03B draft exposed a RLS policy';
  END IF;
  FOREACH v_role IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
    FOREACH v_action IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE'] LOOP
      IF has_table_privilege(v_role,'public.late_cancellation_review_notes',v_action) THEN
        RAISE EXCEPTION 'F3-03B unexpectedly grants % to %',v_action,v_role;
      END IF;
    END LOOP;
  END LOOP;
  IF has_function_privilege('anon',
      'public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)','EXECUTE')
    OR has_function_privilege('authenticated',
      'public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'F3-03B RPC exposed to browser';
  END IF;
  IF NOT has_function_privilege('service_role',
      'public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'F3-03B RPC unavailable to service_role';
  END IF;
  BEGIN
    PERFORM public.record_late_cancellation_review_note(gen_random_uuid(),gen_random_uuid(),
      gen_random_uuid(),'note_test_001','approve','Invalid business action');
    RAISE EXCEPTION 'F3-03B invalid kind was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.record_late_cancellation_review_note(gen_random_uuid(),gen_random_uuid(),
      gen_random_uuid(),'note_test_001','observation','unauthorized actor');
    RAISE EXCEPTION 'F3-03B unrecognized actor was accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM public.late_cancellation_review_notes) THEN
    RAISE EXCEPTION 'F3-03B unauthorized note created';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname='lc_review_note_request'
      AND contype='f' AND conrelid='public.late_cancellation_review_notes'::regclass
  ) THEN
    RAISE EXCEPTION 'F3-03B request and account FK absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger WHERE tgrelid='public.late_cancellation_review_notes'::regclass
      AND tgname='lc_review_note_immutable' AND NOT tgisinternal
  ) THEN RAISE EXCEPTION 'F3-03B immutable trigger absent'; END IF;
END;
$$;
ROLLBACK;
DO $$
BEGIN
  IF to_regprocedure('public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-03B RPC survived rollback';
  END IF;
  IF to_regclass('public.late_cancellation_review_notes') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-03B notes survived rollback';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public'
     AND indexname='late_cancellation_requests_id_account_review_draft') THEN
    RAISE EXCEPTION 'F3-03B draft index survived rollback';
  END IF;
END;
$$;
SELECT 'F3_03B_STAGED_REVIEW_NOTES_ROLLBACK_PASS' AS result;
