-- SHALOM-P05-C (specific corrective): a dedicated, per-message authorization for LOGISTICS notices to a contact known only by a WhatsApp user id.
--
-- Why: the Shalom arrival notice is sent by the order sender with origin `automated`, which recipient.ts always refuses for a BSUID contact
-- (bsuid_automated_blocked). 23 notices failed locally, none reached Meta. Agents (manual_reply) and Flows have their own authorizations; this one
-- is independent of both and does NOT relax them.
--
-- Safe by construction:
--   * additive only: two new tables + one function, no change to existing tables, no data touched, inert until a row exists;
--   * the switch is OFF by default per account (bsuid_logistics_settings.enabled);
--   * every send needs an UNCONSUMED, UNEXPIRED authorization for that exact ledger row (single use, one open per message);
--   * the check re-reads order, shipment, conversation, contact and BSUID at send time and refuses duplicates and equivalent notices already sent;
--   * service_role only (RLS on, no policies, EXECUTE revoked from PUBLIC/anon/authenticated);
--   * every allowed send is audited in contact_identity_audit; blocks are audited by the application (audit_bsuid_event).
-- Rollback: DROP FUNCTION public.bsuid_logistics_send_check(uuid, uuid, uuid, uuid, text); DROP TABLE public.bsuid_logistics_authorizations, public.bsuid_logistics_settings;
-- (nothing else depends on them; the previous image never calls them).

CREATE TABLE IF NOT EXISTS public.bsuid_logistics_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  allowed_templates TEXT[] NOT NULL DEFAULT ARRAY['pedido_llegada_destino', 'pedido_llegada_destino_saldo'],
  max_per_hour INTEGER NOT NULL DEFAULT 10 CHECK (max_per_hour BETWEEN 1 AND 60),
  note TEXT,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.bsuid_logistics_authorizations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  message_id UUID NOT NULL REFERENCES public.order_shipment_messages(id) ON DELETE CASCADE,
  expires_at TIMESTAMPTZ NOT NULL,
  consumed_at TIMESTAMPTZ,
  created_by TEXT,
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (expires_at > created_at)
);
CREATE UNIQUE INDEX IF NOT EXISTS bsuid_logistics_authorizations_open_idx ON public.bsuid_logistics_authorizations (message_id) WHERE consumed_at IS NULL;
CREATE INDEX IF NOT EXISTS bsuid_logistics_authorizations_recent_idx ON public.bsuid_logistics_authorizations (account_id, consumed_at) WHERE consumed_at IS NOT NULL;

ALTER TABLE public.bsuid_logistics_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bsuid_logistics_authorizations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.bsuid_logistics_settings, public.bsuid_logistics_authorizations FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.bsuid_logistics_settings, public.bsuid_logistics_authorizations TO service_role;

CREATE OR REPLACE FUNCTION public.bsuid_logistics_send_check(
  p_account_id UUID, p_contact_id UUID, p_message_id UUID, p_conversation_id UUID, p_template_name TEXT
) RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  st public.bsuid_logistics_settings%ROWTYPE;
  m public.order_shipment_messages%ROWTYPE;
  sh public.order_shipments%ROWTYPE;
  v_contact UUID;
  v_blocked BOOLEAN;
  v_auth UUID;
BEGIN
  IF p_account_id IS NULL OR p_contact_id IS NULL OR p_message_id IS NULL OR p_conversation_id IS NULL OR p_template_name IS NULL THEN RETURN 'invalid_request'; END IF;

  SELECT * INTO st FROM public.bsuid_logistics_settings WHERE account_id = p_account_id;
  IF NOT FOUND OR NOT st.enabled THEN RETURN 'switch_off'; END IF;
  IF NOT (p_template_name = ANY (st.allowed_templates)) THEN RETURN 'template_not_allowed'; END IF;

  -- the ledger row is locked for the whole check: two concurrent sends of one notice cannot both pass
  SELECT * INTO m FROM public.order_shipment_messages WHERE id = p_message_id AND account_id = p_account_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 'message_not_found'; END IF;
  IF m.kind <> 'destination_arrival_customer' THEN RETURN 'kind_not_allowed'; END IF;
  IF m.status <> 'sending' THEN RETURN 'message_not_sending'; END IF;
  IF m.conversation_id IS DISTINCT FROM p_conversation_id THEN RETURN 'conversation_mismatch'; END IF;
  IF m.template_name IS DISTINCT FROM p_template_name THEN RETURN 'template_mismatch'; END IF;
  IF m.wamid IS NOT NULL OR m.message_row_id IS NOT NULL THEN RETURN 'previous_send_evidence'; END IF;

  SELECT c.contact_id INTO v_contact FROM public.conversations c WHERE c.id = p_conversation_id AND c.account_id = p_account_id;
  IF v_contact IS DISTINCT FROM p_contact_id THEN RETURN 'contact_mismatch'; END IF;
  SELECT ct.blocked INTO v_blocked FROM public.contacts ct WHERE ct.id = p_contact_id AND ct.account_id = p_account_id;
  IF NOT FOUND OR COALESCE(v_blocked, FALSE) THEN RETURN 'contact_blocked'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.contact_identities i WHERE i.account_id = p_account_id AND i.contact_id = p_contact_id AND i.kind = 'bsuid' AND i.superseded_at IS NULL) THEN
    RETURN 'no_active_bsuid';
  END IF;

  SELECT * INTO sh FROM public.order_shipments s WHERE s.order_id = m.order_id AND s.account_id = p_account_id;
  IF NOT FOUND OR sh.logistic_status IS DISTINCT FROM 'at_destination' OR sh.tracking_state NOT IN ('active', 'requires_attention')
     OR sh.destination_episode IS DISTINCT FROM m.destination_episode THEN RETURN 'not_at_destination'; END IF;
  IF EXISTS (SELECT 1 FROM public.order_admin_closures a WHERE a.order_id = m.order_id) THEN RETURN 'order_closed'; END IF;

  -- idempotency per arrival episode, and no equivalent notice already given by a person or another automation since the arrival
  IF EXISTS (SELECT 1 FROM public.order_shipment_messages x WHERE x.order_id = m.order_id AND x.destination_episode = m.destination_episode AND x.kind = m.kind
               AND x.id <> m.id AND x.status IN ('sent', 'sending', 'uncertain')) THEN RETURN 'duplicate_risk'; END IF;
  IF EXISTS (SELECT 1 FROM public.messages x WHERE x.conversation_id = p_conversation_id AND x.template_name = ANY (st.allowed_templates)
               AND x.created_at >= COALESCE(sh.destination_entered_at, m.created_at)) THEN RETURN 'equivalent_notice_exists'; END IF;

  IF (SELECT count(*) FROM public.bsuid_logistics_authorizations a WHERE a.account_id = p_account_id AND a.consumed_at > now() - interval '1 hour') >= st.max_per_hour THEN
    RETURN 'rate_limited';
  END IF;

  -- the authorization is consumed atomically; a failed Meta call after this point does NOT give it back (authorize again explicitly)
  UPDATE public.bsuid_logistics_authorizations a SET consumed_at = now()
   WHERE a.message_id = p_message_id AND a.account_id = p_account_id AND a.consumed_at IS NULL AND a.expires_at > now()
  RETURNING a.id INTO v_auth;
  IF v_auth IS NULL THEN RETURN 'not_authorized'; END IF;

  INSERT INTO public.contact_identity_audit (account_id, contact_id, event, origin, detail)
  VALUES (p_account_id, p_contact_id, 'logistics_notice_allowed', 'logistics_notice',
          jsonb_build_object('message_id', p_message_id, 'authorization_id', v_auth, 'template', left(p_template_name, 60)));
  RETURN 'ok';
END;
$$;

REVOKE ALL ON FUNCTION public.bsuid_logistics_send_check(UUID, UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bsuid_logistics_send_check(UUID, UUID, UUID, UUID, TEXT) TO service_role;
