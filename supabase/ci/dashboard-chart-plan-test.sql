-- Both dashboard aggregates must run without plain index scans and keep their fixed search_path and invoker security.
DO $$
DECLARE bad text;
BEGIN
  SELECT string_agg(p.proname, ', ') INTO bad
    FROM pg_proc p
   WHERE p.oid IN ('public.dashboard_message_series(timestamptz, text)'::regprocedure, 'public.dashboard_response_time(timestamptz, text)'::regprocedure)
     AND (p.prosecdef OR NOT coalesce(p.proconfig, '{}') @> ARRAY['enable_indexscan=off', 'search_path=public, pg_temp']);
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'DASHBOARD_CHART_PLAN FAIL: %', bad; END IF;
  RAISE NOTICE 'DASHBOARD_CHART_PLAN: ALL PASS';
END $$;
