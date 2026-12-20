-- Puts the global index back. It NEVER closes, deletes or reactivates a run or a message: while anything is incompatible it
-- prints the inventory and refuses. Resolve each case (docs/flows/followup-lanes-activation.md) and run it again.
\set ON_ERROR_STOP on
\ir flow-lanes-reversal-check.sql
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.flow_runs IN SHARE ROW EXCLUSIVE MODE;
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.account_flow_followup_settings WHERE mode = 'on') THEN
    RAISE EXCEPTION 'refused: switch every account off or draining first';
  END IF;
  IF EXISTS (SELECT 1 FROM public.flow_runs WHERE status = 'active' GROUP BY account_id, contact_id HAVING count(*) > 1) THEN
    RAISE EXCEPTION 'refused: contacts with more than one active run remain (see the inventory)';
  END IF;
  IF EXISTS (SELECT 1 FROM public.flow_inbound_queue WHERE state = 'pending') THEN
    RAISE EXCEPTION 'refused: messages are still waiting in the queue';
  END IF;
  IF EXISTS (SELECT 1 FROM public.flow_inbound_queue WHERE state = 'review' AND reviewed_at IS NULL) THEN
    RAISE EXCEPTION 'refused: messages with an unknown result have not been looked at';
  END IF;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS idx_one_active_run_per_contact ON public.flow_runs (account_id, contact_id) WHERE status = 'active';
COMMIT;
