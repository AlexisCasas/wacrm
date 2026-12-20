-- Refuses while held messages marked as seen exist: dropping the columns would lose who saw them. Export them first.
BEGIN;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.flow_inbound_queue WHERE reviewed_at IS NOT NULL) THEN
    RAISE EXCEPTION 'refused: reviewed messages exist';
  END IF;
END $$;
DROP TRIGGER IF EXISTS flow_runs_lane_zdrain_guard ON public.flow_runs;
DROP FUNCTION IF EXISTS public.flow_run_drain_guard();
ALTER TABLE public.flow_inbound_queue DROP COLUMN IF EXISTS reviewed_at, DROP COLUMN IF EXISTS reviewed_by;
COMMIT;
