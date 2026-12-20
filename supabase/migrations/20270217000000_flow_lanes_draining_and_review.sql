-- FLOW-LANES-04: draining creates no new incompatible run, and a held message marked as seen keeps its evidence.
SET lock_timeout = '5s';

ALTER TABLE public.flow_inbound_queue ADD COLUMN IF NOT EXISTS reviewed_at timestamptz, ADD COLUMN IF NOT EXISTS reviewed_by uuid;

-- While an account drains, a NEW run is refused for a contact that already has one, so the set that blocks the return to
-- "one run per contact" can only shrink. Reactivating a run that was just interrupted is not refused: nothing is left closed.
CREATE OR REPLACE FUNCTION public.flow_run_drain_guard() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NEW.status <> 'active' THEN RETURN NEW; END IF;
  PERFORM 1 FROM account_flow_followup_settings s WHERE s.account_id = NEW.account_id AND s.mode = 'draining' FOR SHARE;
  IF NOT FOUND THEN RETURN NEW; END IF;
  IF EXISTS (SELECT 1 FROM flow_runs r WHERE r.account_id = NEW.account_id AND r.contact_id = NEW.contact_id AND r.status = 'active') THEN
    RAISE EXCEPTION 'duplicate key: flow_lane_draining' USING ERRCODE = 'unique_violation';
  END IF;
  RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.flow_run_drain_guard() FROM PUBLIC, anon, authenticated;
-- Named to fire AFTER flow_runs_lane_guard (triggers run in name order): that one already refuses new follow-up lanes.
DROP TRIGGER IF EXISTS flow_runs_lane_zdrain_guard ON public.flow_runs;
CREATE TRIGGER flow_runs_lane_zdrain_guard BEFORE INSERT ON public.flow_runs FOR EACH ROW EXECUTE FUNCTION public.flow_run_drain_guard();
RESET lock_timeout;
