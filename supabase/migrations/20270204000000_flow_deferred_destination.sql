-- 20270204000000_flow_deferred_destination
--
-- ROS-09A: a destination requested while a product flow is still sending is kept and served after that flow completes.
--
-- Additive and OFF by default: nothing changes for an account without an enabled row in flow_deferred_destination_settings.
-- Only references are stored (WhatsApp message id, internal ids); never the message text.
-- Rollback: supabase/release/ros09a-deferred-destination-rollback.sql

CREATE TABLE IF NOT EXISTS public.flow_deferred_destination_settings (
  account_id            uuid PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled               boolean NOT NULL DEFAULT false,
  product_field_id      uuid NOT NULL,
  destination_field_id  uuid NOT NULL,
  max_age_seconds       integer NOT NULL DEFAULT 900 CHECK (max_age_seconds BETWEEN 60 AND 3600),
  updated_at            timestamptz NOT NULL DEFAULT now(),
  CHECK (product_field_id <> destination_field_id)
);

CREATE TABLE IF NOT EXISTS public.flow_deferred_destinations (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id          uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  contact_id          uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  conversation_id     uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  source_run_id       uuid NOT NULL REFERENCES public.flow_runs(id) ON DELETE CASCADE,
  source_message_id   text NOT NULL,
  target_flow_id      uuid NOT NULL REFERENCES public.flows(id) ON DELETE CASCADE,
  status              text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'claimed', 'started', 'skipped', 'held')),
  reason              text,
  destination_run_id  uuid REFERENCES public.flow_runs(id) ON DELETE SET NULL,
  created_at          timestamptz NOT NULL DEFAULT now(),
  claimed_at          timestamptz,
  updated_at          timestamptz NOT NULL DEFAULT now(),
  -- one inbound event can never queue two requests (webhook retries, concurrent workers)
  UNIQUE (account_id, source_message_id)
);
CREATE INDEX IF NOT EXISTS flow_deferred_destinations_open
  ON public.flow_deferred_destinations (account_id, contact_id) WHERE status IN ('pending', 'claimed');

ALTER TABLE public.flow_deferred_destination_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.flow_deferred_destinations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.flow_deferred_destination_settings, public.flow_deferred_destinations FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.flow_deferred_destination_settings, public.flow_deferred_destinations TO service_role;

-- Hard exactly-once guard: the run that serves a request carries its id from the INSERT on, and only one such run can ever exist.
CREATE UNIQUE INDEX IF NOT EXISTS flow_runs_deferred_destination_once
  ON public.flow_runs ((vars ->> 'deferred_destination_id')) WHERE vars ? 'deferred_destination_id';

-- Takes at most ONE request of a contact that may be served now. Every gate is re-checked here, under a per-contact lock.
CREATE OR REPLACE FUNCTION public.flow_deferred_destination_claim(p_account uuid, p_contact uuid)
RETURNS TABLE (id uuid, conversation_id uuid, source_run_id uuid, target_flow_id uuid, source_message_id text)
LANGUAGE plpgsql SET search_path = public AS $$
#variable_conflict use_column
DECLARE
  v_cfg public.flow_deferred_destination_settings%ROWTYPE;
  v_row public.flow_deferred_destinations%ROWTYPE;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('flow_deferred:' || p_account::text || ':' || p_contact::text, 0));

  -- A claim abandoned by a crash: if its run exists it was started; if not, no run row means nothing was sent, so it may be retried.
  UPDATE public.flow_deferred_destinations d
     SET status = CASE WHEN r.id IS NULL THEN 'pending' ELSE 'started' END, destination_run_id = r.id, claimed_at = NULL, updated_at = now()
    FROM (SELECT x.id AS did, fr.id FROM public.flow_deferred_destinations x
            LEFT JOIN public.flow_runs fr ON fr.vars ? 'deferred_destination_id' AND fr.vars ->> 'deferred_destination_id' = x.id::text
           WHERE x.account_id = p_account AND x.contact_id = p_contact AND x.status = 'claimed' AND x.claimed_at < now() - interval '2 minutes') r
   WHERE d.id = r.did;

  SELECT * INTO v_cfg FROM public.flow_deferred_destination_settings s WHERE s.account_id = p_account;
  IF NOT FOUND OR NOT v_cfg.enabled THEN
    UPDATE public.flow_deferred_destinations d SET status = 'skipped', reason = 'disabled', updated_at = now()
     WHERE d.account_id = p_account AND d.contact_id = p_contact AND d.status = 'pending';
    RETURN;
  END IF;

  -- Reasons that close a request for good. Order matters only for which reason gets recorded.
  UPDATE public.flow_deferred_destinations d SET status = 'skipped', updated_at = now(), reason = CASE
      WHEN d.created_at < now() - make_interval(secs => v_cfg.max_age_seconds) THEN 'expired'
      WHEN EXISTS (SELECT 1 FROM public.contacts c WHERE c.id = d.contact_id AND c.blocked) THEN 'contact_blocked'
      WHEN EXISTS (SELECT 1 FROM public.contact_automation_settings s WHERE s.account_id = d.account_id AND s.contact_id = d.contact_id AND s.keyword_automations_paused) THEN 'paused'
      WHEN EXISTS (SELECT 1 FROM public.contact_automation_settings s WHERE s.account_id = d.account_id AND s.contact_id = d.contact_id AND s.order_stop_at >= d.created_at) THEN 'order_confirmed'
      WHEN EXISTS (SELECT 1 FROM public.messages m WHERE m.conversation_id = d.conversation_id AND m.sender_type = 'agent' AND m.created_at >= d.created_at) THEN 'agent_replied'
      WHEN NOT EXISTS (SELECT 1 FROM public.flows f WHERE f.id = d.target_flow_id AND f.account_id = d.account_id AND f.status = 'active') THEN 'target_inactive'
      ELSE 'source_not_completed' END
   WHERE d.account_id = p_account AND d.contact_id = p_contact AND d.status = 'pending'
     AND (d.created_at < now() - make_interval(secs => v_cfg.max_age_seconds)
       OR EXISTS (SELECT 1 FROM public.contacts c WHERE c.id = d.contact_id AND c.blocked)
       OR EXISTS (SELECT 1 FROM public.contact_automation_settings s WHERE s.account_id = d.account_id AND s.contact_id = d.contact_id
                   AND (s.keyword_automations_paused OR s.order_stop_at >= d.created_at))
       OR EXISTS (SELECT 1 FROM public.messages m WHERE m.conversation_id = d.conversation_id AND m.sender_type = 'agent' AND m.created_at >= d.created_at)
       OR NOT EXISTS (SELECT 1 FROM public.flows f WHERE f.id = d.target_flow_id AND f.account_id = d.account_id AND f.status = 'active')
       -- the product flow failed, was taken over or timed out: its outcome is not a success, so nothing is sent automatically
       OR EXISTS (SELECT 1 FROM public.flow_runs r WHERE r.id = d.source_run_id AND r.status <> 'active'
                   AND NOT (r.status = 'completed' AND r.end_reason = 'end_node')));

  -- Different destinations for the same product flow: no rule is agreed, so none is chosen and a person answers.
  UPDATE public.flow_deferred_destinations d SET status = 'held', reason = 'multiple_destinations', updated_at = now()
   WHERE d.account_id = p_account AND d.contact_id = p_contact AND d.status = 'pending'
     AND EXISTS (SELECT 1 FROM public.flow_deferred_destinations o
                  WHERE o.source_run_id = d.source_run_id AND o.target_flow_id <> d.target_flow_id AND o.status IN ('pending', 'claimed', 'started', 'held'));
  -- The same destination asked again: served once.
  UPDATE public.flow_deferred_destinations d SET status = 'skipped', reason = 'duplicate', updated_at = now()
   WHERE d.account_id = p_account AND d.contact_id = p_contact AND d.status = 'pending'
     AND EXISTS (SELECT 1 FROM public.flow_deferred_destinations o
                  WHERE o.source_run_id = d.source_run_id AND o.target_flow_id = d.target_flow_id AND o.id <> d.id
                    AND (o.status IN ('claimed', 'started') OR (o.status = 'pending' AND (o.created_at, o.id) < (d.created_at, d.id))));

  -- One run per contact: while anything is active the request waits.
  IF EXISTS (SELECT 1 FROM public.flow_runs r WHERE r.account_id = p_account AND r.contact_id = p_contact AND r.status = 'active')
     OR EXISTS (SELECT 1 FROM public.flow_deferred_destinations d WHERE d.account_id = p_account AND d.contact_id = p_contact AND d.status = 'claimed') THEN
    RETURN;
  END IF;

  SELECT d.* INTO v_row FROM public.flow_deferred_destinations d JOIN public.flow_runs r ON r.id = d.source_run_id
   WHERE d.account_id = p_account AND d.contact_id = p_contact AND d.status = 'pending' AND r.status = 'completed' AND r.end_reason = 'end_node'
   ORDER BY d.created_at, d.id LIMIT 1;
  IF NOT FOUND THEN RETURN; END IF;

  UPDATE public.flow_deferred_destinations d SET status = 'claimed', claimed_at = now(), updated_at = now() WHERE d.id = v_row.id;
  RETURN QUERY SELECT v_row.id, v_row.conversation_id, v_row.source_run_id, v_row.target_flow_id, v_row.source_message_id;
END $$;

REVOKE ALL ON FUNCTION public.flow_deferred_destination_claim(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.flow_deferred_destination_claim(uuid, uuid) TO service_role;
