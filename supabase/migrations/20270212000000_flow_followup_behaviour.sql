-- FLOW-LANES-02: what the engine needs to USE lanes. Additive; nothing changes while an account's switch is off.
SET lock_timeout = '5s';

ALTER TABLE public.account_flow_followup_settings
  ADD COLUMN IF NOT EXISTS product_field_id uuid,
  ADD COLUMN IF NOT EXISTS destination_field_id uuid;

-- Which inbound messages were used to serve another flow, so a follow-up does not take them for a reply to the product.
CREATE TABLE IF NOT EXISTS public.flow_inbound_uses (
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  contact_id uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  message_wamid text NOT NULL,
  use text NOT NULL CHECK (use IN ('destination')),
  run_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, message_wamid)
);
ALTER TABLE public.flow_inbound_uses ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.flow_inbound_uses FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.flow_inbound_uses TO service_role;

-- The new product has sent something: close the old follow-up and give the new run its place, in one transaction.
CREATE OR REPLACE FUNCTION public.flow_followup_promote(p_account uuid, p_contact uuid, p_run uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public, pg_temp AS $$
BEGIN
  -- Lock the new run first: two promotions of the same run serialise, and a run that is not pending changes nothing.
  PERFORM 1 FROM public.flow_runs WHERE id = p_run AND account_id = p_account AND contact_id = p_contact AND lane = 'follow_up_pending' FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE public.flow_runs SET status = 'paused_by_agent', ended_at = clock_timestamp(), end_reason = 'followup_replaced',
         wait_until = NULL, wait_node_key = NULL, wait_claim_token = NULL, wait_claimed_at = NULL
   WHERE account_id = p_account AND contact_id = p_contact AND lane = 'follow_up' AND status = 'active';
  UPDATE public.flow_runs SET lane = 'follow_up' WHERE id = p_run AND status = 'active';
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.flow_followup_promote(uuid, uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.flow_followup_promote(uuid, uuid, uuid) TO service_role;
