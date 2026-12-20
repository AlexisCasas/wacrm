-- Refuses while a reminder is running: it is never closed to make room. The lane CHECK stays widened if ended reminder runs exist.
BEGIN;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM public.flow_runs WHERE lane = 'reminder' AND status = 'active') THEN
    RAISE EXCEPTION 'refused: payment reminder runs are still active';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.flow_runs WHERE lane = 'reminder') THEN
    ALTER TABLE public.flow_runs DROP CONSTRAINT IF EXISTS flow_runs_lane_check;
    ALTER TABLE public.flow_runs ADD CONSTRAINT flow_runs_lane_check CHECK (lane IN ('main', 'follow_up', 'follow_up_pending'));
  END IF;
END $$;
DROP FUNCTION IF EXISTS public.flow_pause_for_seller(uuid, uuid);
DELETE FROM public.flow_inbound_uses WHERE use = 'other_flow';
ALTER TABLE public.flow_inbound_uses DROP CONSTRAINT IF EXISTS flow_inbound_uses_use_check;
ALTER TABLE public.flow_inbound_uses ADD CONSTRAINT flow_inbound_uses_use_check CHECK (use IN ('destination'));
COMMIT;
