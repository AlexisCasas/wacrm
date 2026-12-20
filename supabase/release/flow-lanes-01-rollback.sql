-- Rollback of 20270209000000_flow_run_lanes_foundation.sql. Refuses while any state depends on lanes. Discards historical lane values.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.flow_runs, public.account_flow_followup_settings IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.flow_runs WHERE status = 'active' AND lane <> 'main') THEN
    RAISE EXCEPTION 'flow lanes rollback refused: active non-main runs exist';
  END IF;
  IF EXISTS (SELECT 1 FROM public.account_flow_followup_settings WHERE mode <> 'off') THEN
    RAISE EXCEPTION 'flow lanes rollback refused: an account is not off';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
                 WHERE c.relname = 'idx_one_active_run_per_contact' AND i.indrelid = 'public.flow_runs'::regclass AND i.indisunique AND i.indisvalid) THEN
    RAISE EXCEPTION 'flow lanes rollback refused: recreate idx_one_active_run_per_contact first';
  END IF;
END $$;
DROP TRIGGER IF EXISTS flow_runs_lane_guard ON public.flow_runs;
DROP INDEX IF EXISTS public.uq_flow_runs_active_lane;
DROP TABLE IF EXISTS public.account_flow_followup_settings;
DROP FUNCTION IF EXISTS public.flow_run_lane_guard();
DROP FUNCTION IF EXISTS public.flow_followup_mode_guard();
DROP TRIGGER IF EXISTS flow_runs_reminder_bind ON public.flow_runs; -- 20270218 depends on the column; its own rollback comes first, this only unblocks the drop
ALTER TABLE public.flow_runs DROP COLUMN IF EXISTS lane;
COMMIT;
