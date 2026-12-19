-- Rollback of 20270209000000_flow_run_lanes_foundation.sql. Refuses while any state depends on lanes.
BEGIN;
LOCK TABLE public.flow_runs IN SHARE ROW EXCLUSIVE MODE;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.flow_runs WHERE status = 'active' AND lane <> 'main') THEN
    RAISE EXCEPTION 'flow lanes rollback refused: active non-main runs exist';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'idx_one_active_run_per_contact') THEN
    RAISE EXCEPTION 'flow lanes rollback refused: recreate idx_one_active_run_per_contact first';
  END IF;
END $$;
DROP TRIGGER IF EXISTS flow_runs_lane_guard ON public.flow_runs;
DROP INDEX IF EXISTS public.uq_flow_runs_active_lane;
DROP TABLE IF EXISTS public.account_flow_followup_settings;
DROP FUNCTION IF EXISTS public.flow_run_lane_guard();
DROP FUNCTION IF EXISTS public.flow_followup_mode_guard();
ALTER TABLE public.flow_runs DROP COLUMN IF EXISTS lane;
COMMIT;
