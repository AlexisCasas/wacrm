-- F3 NR-02 draft schema smoke. Runs ONLY on a disposable GitHub runner.
-- Rollback below means even the disposable local DB is left unchanged.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql

DO $$
DECLARE
  t TEXT;
  public_reader TEXT;
  has_rls BOOLEAN;
  has_policy BOOLEAN;
  allowed BOOLEAN;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'non_pickup_case_settings',
    'non_pickup_cases',
    'non_pickup_case_events',
    'non_pickup_case_requests'
  ] LOOP
    IF to_regclass('public.' || t) IS NULL THEN
      RAISE EXCEPTION 'missing F3 draft table: %', t;
    END IF;
    SELECT relrowsecurity INTO has_rls
      FROM pg_class WHERE oid = to_regclass('public.' || t);
    IF has_rls IS DISTINCT FROM TRUE THEN
      RAISE EXCEPTION 'RLS missing on %', t;
    END IF;
    SELECT EXISTS(SELECT 1 FROM pg_policies
      WHERE schemaname = 'public' AND tablename = t) INTO has_policy;
    IF has_policy THEN
      RAISE EXCEPTION 'draft unexpectedly has active policies for %', t;
    END IF;
    FOREACH public_reader IN ARRAY ARRAY['anon', 'authenticated'] LOOP
      SELECT (
        has_table_privilege(public_reader, 'public.' || t, 'SELECT')
        OR has_table_privilege(public_reader, 'public.' || t, 'INSERT')
        OR has_table_privilege(public_reader, 'public.' || t, 'UPDATE')
        OR has_table_privilege(public_reader, 'public.' || t, 'DELETE')
      ) INTO allowed;
      IF allowed THEN
        RAISE EXCEPTION 'browser role % has privileges on %', public_reader, t;
      END IF;
    END LOOP;
  END LOOP;

  IF NOT EXISTS (
    SELECT 1 FROM pg_indexes
      WHERE schemaname = 'public' AND indexname = 'non_pickup_cases_one_open_order'
        AND indexdef LIKE '%WHERE (management_status <> %'
  ) THEN
    RAISE EXCEPTION 'one-active-case protection missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'non_pickup_case_events_case'
      AND contype = 'f'
  ) THEN
    RAISE EXCEPTION 'same-account event FK missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'non_pickup_case_requests_pkey'
  ) THEN
    RAISE EXCEPTION 'idempotency PK missing';
  END IF;
END;
$$;

-- These DDL statements are verified inside the transaction only.
ROLLBACK;

DO $$
BEGIN
  IF to_regclass('public.non_pickup_cases') IS NOT NULL
     OR to_regclass('public.non_pickup_case_events') IS NOT NULL
     OR to_regclass('public.non_pickup_case_requests') IS NOT NULL
     OR to_regclass('public.non_pickup_case_settings') IS NOT NULL
  THEN
    RAISE EXCEPTION 'draft schema was not rolled back';
  END IF;
END;
$$;
SELECT 'F3_NR02_STAGED_SQL_TRANSACTION_ROLLBACK_PASS' AS result;
