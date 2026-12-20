-- Puts the global index back. Every account must be 'off' or 'draining' first, so no new follow-up can appear. A follow-up that is
-- still active next to another run of the same contact is CLOSED (paused, end_reason 'lanes_reverted'); it is not resumed later.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '5s';
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.account_flow_followup_settings WHERE mode = 'on') THEN
    RAISE EXCEPTION 'refused: switch every account off or draining first';
  END IF;
END $$;
LOCK TABLE public.flow_runs IN SHARE ROW EXCLUSIVE MODE;
UPDATE public.flow_runs r SET status = 'paused_by_agent', ended_at = clock_timestamp(), end_reason = 'lanes_reverted',
       wait_until = NULL, wait_node_key = NULL, wait_claim_token = NULL, wait_claimed_at = NULL
 WHERE r.status = 'active' AND r.lane <> 'main'
   AND EXISTS (SELECT 1 FROM public.flow_runs o WHERE o.status = 'active' AND o.account_id = r.account_id AND o.contact_id = r.contact_id AND o.id <> r.id);
CREATE UNIQUE INDEX IF NOT EXISTS idx_one_active_run_per_contact ON public.flow_runs (account_id, contact_id) WHERE status = 'active';
COMMIT;
