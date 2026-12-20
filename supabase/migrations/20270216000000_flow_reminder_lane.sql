-- FLOW-REMINDER-01: a marked payment reminder gets its own lane, so another flow or the seller's message never takes its place.
-- Additive; nothing changes while an account's lane switch is off.
SET lock_timeout = '5s';

ALTER TABLE public.flow_runs DROP CONSTRAINT IF EXISTS flow_runs_lane_check;
ALTER TABLE public.flow_runs ADD CONSTRAINT flow_runs_lane_check CHECK (lane IN ('main', 'follow_up', 'follow_up_pending', 'reminder'));

-- 'other_flow': the message was taken by another flow, so the reminder does not count it as a reply to itself.
ALTER TABLE public.flow_inbound_uses DROP CONSTRAINT IF EXISTS flow_inbound_uses_use_check;
ALTER TABLE public.flow_inbound_uses ADD CONSTRAINT flow_inbound_uses_use_check CHECK (use IN ('destination', 'other_flow'));

-- The seller wrote. One statement, so it can never act on half of the facts: an account without lanes pauses every active run
-- (as always); a lane account pauses only main runs that are not marked as payment reminder.
CREATE OR REPLACE FUNCTION public.flow_pause_for_seller(p_account uuid, p_contact uuid)
RETURNS integer LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp AS $$
DECLARE v_count integer;
BEGIN
  UPDATE public.flow_runs r SET status = 'paused_by_agent', ended_at = clock_timestamp(), end_reason = 'agent_replied'
   WHERE r.account_id = p_account AND r.contact_id = p_contact AND r.status = 'active'
     AND (NOT EXISTS (SELECT 1 FROM public.account_flow_followup_settings s WHERE s.account_id = p_account AND s.mode IN ('on', 'draining'))
          OR (r.lane = 'main' AND NOT EXISTS (SELECT 1 FROM public.flow_followup_roles x
                WHERE x.account_id = p_account AND x.role = 'payment_reminder' AND (x.flow_id = r.flow_id OR x.flow_id = r.current_flow_id))));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;
REVOKE ALL ON FUNCTION public.flow_pause_for_seller(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.flow_pause_for_seller(uuid, uuid) TO service_role;
RESET lock_timeout;
