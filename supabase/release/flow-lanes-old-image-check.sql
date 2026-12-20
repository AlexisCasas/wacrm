-- Run again immediately before returning to an image without lanes, or removing migrations. Changes nothing; fails if unsafe.
\set ON_ERROR_STOP on
\ir flow-lanes-reversal-check.sql
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.account_flow_followup_settings WHERE mode = 'on')
     OR EXISTS (SELECT 1 FROM public.flow_runs WHERE status = 'active' AND lane <> 'main')
     OR EXISTS (SELECT 1 FROM public.flow_inbound_queue WHERE state = 'pending' OR (state = 'review' AND reviewed_at IS NULL))
     OR to_regclass('public.idx_one_active_run_per_contact') IS NULL THEN
    RAISE EXCEPTION 'NOT SAFE to return to an image without lanes';
  END IF;
  RAISE NOTICE 'FLOW_LANES_OLD_IMAGE: SAFE';
END $$;
