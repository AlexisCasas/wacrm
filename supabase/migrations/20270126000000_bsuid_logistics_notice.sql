-- SHALOM-P05-C (specific corrective): a dedicated, per-message authorization for LOGISTICS notices to a contact known only by a WhatsApp user id.
--
-- Why: the Shalom arrival notice is sent by the order sender with origin `automated`, which recipient.ts always refuses for a BSUID contact
-- (bsuid_automated_blocked). 23 notices failed locally, none reached Meta. Agents (manual_reply) and Flows have their own authorizations; this one
-- is independent of both and does NOT relax them.
--
-- Safe by construction:
--   * additive only: two new tables + three functions, no change to existing tables, no data touched, inert until a row exists;
--   * the switch is OFF by default per account (bsuid_logistics_settings.enabled);
--   * every send needs an UNCONSUMED, UNEXPIRED, UNREVOKED authorization for that exact ledger row (single use, one open per message). The
--     authorization is BOUND, when it is created, to the message kind, the effective template name and language, the order, the conversation,
--     the contact and the ACTIVE BSUID identity; at send time every one of them is compared again, together with the claim token and the live lease
--     of the notice (an old worker cannot consume it) and the BSUID value the transport is about to use;
--   * the check re-reads order, shipment, cancellation, closure, conversation, contact and identity at send time and refuses duplicates, equivalent
--     notices and ANY message written in the conversation after the authorization was created;
--   * the hourly cap is serialized per account (advisory transaction lock), so concurrent sends of different notices cannot overshoot it;
--   * service_role only (RLS on, no policies, EXECUTE revoked from PUBLIC/anon/authenticated);
--   * every allowed send is audited in contact_identity_audit; blocks are audited by the application (audit_bsuid_event).
-- Rollback (preserves evidence): UPDATE public.bsuid_logistics_settings SET enabled = false; SELECT public.bsuid_logistics_revoke_open(<account>);
-- restore the previous image. The tables and the audit rows are KEPT; only a later, explicit decision may drop them.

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
  -- the binding, captured when the authorization is created
  kind TEXT NOT NULL,
  order_id UUID NOT NULL,
  conversation_id UUID NOT NULL,
  contact_id UUID NOT NULL,
  identity_id UUID NOT NULL,
  template_name TEXT NOT NULL,
  template_language TEXT NOT NULL,
  free_text_reviewed BOOLEAN NOT NULL DEFAULT FALSE,
  expires_at TIMESTAMPTZ NOT NULL,
  consumed_at TIMESTAMPTZ,
  consumed_claim_token UUID,
  consumed_attempt INTEGER,
  revoked_at TIMESTAMPTZ,
  created_by TEXT,
  note TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (expires_at > created_at),
  CHECK (consumed_at IS NULL OR revoked_at IS NULL)
);
CREATE UNIQUE INDEX IF NOT EXISTS bsuid_logistics_authorizations_open_idx ON public.bsuid_logistics_authorizations (message_id) WHERE consumed_at IS NULL AND revoked_at IS NULL;
CREATE INDEX IF NOT EXISTS bsuid_logistics_authorizations_recent_idx ON public.bsuid_logistics_authorizations (account_id, consumed_at) WHERE consumed_at IS NOT NULL;

ALTER TABLE public.bsuid_logistics_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bsuid_logistics_authorizations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.bsuid_logistics_settings, public.bsuid_logistics_authorizations FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.bsuid_logistics_settings, public.bsuid_logistics_authorizations TO service_role;

-- Creates the authorization for ONE ledger row, capturing the binding from the rows as they are NOW. An operator (service_role) calls it, one notice at
-- a time; the person must confirm that the conversation was reviewed for free-text notices written by agents (the template control cannot see those).
CREATE OR REPLACE FUNCTION public.bsuid_logistics_authorize(
  p_account_id UUID, p_message_id UUID, p_created_by TEXT, p_ttl_minutes INTEGER DEFAULT 30, p_free_text_reviewed BOOLEAN DEFAULT FALSE, p_note TEXT DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  st public.bsuid_logistics_settings%ROWTYPE;
  m public.order_shipment_messages%ROWTYPE;
  v_contact UUID;
  v_identity UUID;
  v_id UUID;
BEGIN
  IF p_account_id IS NULL OR p_message_id IS NULL OR COALESCE(btrim(p_created_by), '') = '' THEN RETURN jsonb_build_object('ok', false, 'reason', 'invalid_request'); END IF;
  IF p_ttl_minutes IS NULL OR p_ttl_minutes NOT BETWEEN 1 AND 240 THEN RETURN jsonb_build_object('ok', false, 'reason', 'invalid_ttl'); END IF;
  IF p_free_text_reviewed IS NOT TRUE THEN RETURN jsonb_build_object('ok', false, 'reason', 'review_required'); END IF;
  SELECT * INTO st FROM public.bsuid_logistics_settings WHERE account_id = p_account_id;
  IF NOT FOUND OR NOT st.enabled THEN RETURN jsonb_build_object('ok', false, 'reason', 'switch_off'); END IF;
  SELECT * INTO m FROM public.order_shipment_messages WHERE id = p_message_id AND account_id = p_account_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'message_not_found'); END IF;
  IF m.kind <> 'destination_arrival_customer' THEN RETURN jsonb_build_object('ok', false, 'reason', 'kind_not_allowed'); END IF;
  IF m.status NOT IN ('failed', 'pending', 'claimed', 'sending') THEN RETURN jsonb_build_object('ok', false, 'reason', 'message_state_not_authorizable'); END IF;
  IF m.template_name IS NULL OR m.template_language IS NULL OR m.conversation_id IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'ledger_incomplete'); END IF;
  IF NOT (m.template_name = ANY (st.allowed_templates)) THEN RETURN jsonb_build_object('ok', false, 'reason', 'template_not_allowed'); END IF;
  IF m.wamid IS NOT NULL OR m.message_row_id IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'previous_send_evidence'); END IF;
  SELECT c.contact_id INTO v_contact FROM public.conversations c WHERE c.id = m.conversation_id AND c.account_id = p_account_id;
  IF v_contact IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'contact_mismatch'); END IF;
  SELECT i.id INTO v_identity FROM public.contact_identities i WHERE i.account_id = p_account_id AND i.contact_id = v_contact AND i.kind = 'bsuid' AND i.superseded_at IS NULL;
  IF v_identity IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'no_active_bsuid'); END IF;
  -- one open authorization per notice: a second call replaces nothing and returns the refusal
  IF EXISTS (SELECT 1 FROM public.bsuid_logistics_authorizations a WHERE a.message_id = p_message_id AND a.consumed_at IS NULL AND a.revoked_at IS NULL AND a.expires_at > now()) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'already_authorized');
  END IF;
  UPDATE public.bsuid_logistics_authorizations SET revoked_at = now() WHERE message_id = p_message_id AND consumed_at IS NULL AND revoked_at IS NULL;
  INSERT INTO public.bsuid_logistics_authorizations (account_id, message_id, kind, order_id, conversation_id, contact_id, identity_id, template_name, template_language, free_text_reviewed, expires_at, created_by, note)
  VALUES (p_account_id, p_message_id, m.kind, m.order_id, m.conversation_id, v_contact, v_identity, m.template_name, m.template_language, TRUE, now() + make_interval(mins => p_ttl_minutes), left(p_created_by, 80), left(p_note, 200))
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok', true, 'authorization_id', v_id);
END;
$$;

-- Makes every open authorization of the account unusable (used when the pilot ends or is rolled back). Consumed authorizations and audit rows are kept.
CREATE OR REPLACE FUNCTION public.bsuid_logistics_revoke_open(p_account_id UUID) RETURNS INTEGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE n INTEGER;
BEGIN
  UPDATE public.bsuid_logistics_authorizations SET revoked_at = now() WHERE account_id = p_account_id AND consumed_at IS NULL AND revoked_at IS NULL;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION public.bsuid_logistics_send_check(
  p_account_id UUID, p_contact_id UUID, p_message_id UUID, p_conversation_id UUID, p_template_name TEXT, p_template_language TEXT, p_claim_token UUID, p_bsuid TEXT, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE
  st public.bsuid_logistics_settings%ROWTYPE;
  m public.order_shipment_messages%ROWTYPE;
  sh public.order_shipments%ROWTYPE;
  au public.bsuid_logistics_authorizations%ROWTYPE;
  v_contact UUID;
  v_blocked BOOLEAN;
  v_identity UUID;
  v_identity_value TEXT;
BEGIN
  IF p_account_id IS NULL OR p_contact_id IS NULL OR p_message_id IS NULL OR p_conversation_id IS NULL OR p_template_name IS NULL OR p_template_language IS NULL
     OR p_claim_token IS NULL OR COALESCE(p_bsuid, '') = '' OR p_now IS NULL THEN RETURN 'invalid_request'; END IF;

  SELECT * INTO st FROM public.bsuid_logistics_settings WHERE account_id = p_account_id;
  IF NOT FOUND OR NOT st.enabled THEN RETURN 'switch_off'; END IF;
  IF NOT (p_template_name = ANY (st.allowed_templates)) THEN RETURN 'template_not_allowed'; END IF;

  -- ONE check at a time per account: the hourly cap below is read and spent inside this lock, so concurrent sends of different notices cannot overshoot it
  PERFORM pg_advisory_xact_lock(hashtextextended('bsuid_logistics:' || p_account_id::text, 0));

  -- the ledger row is locked for the whole check: two concurrent sends of one notice cannot both pass
  SELECT * INTO m FROM public.order_shipment_messages WHERE id = p_message_id AND account_id = p_account_id FOR UPDATE;
  IF NOT FOUND THEN RETURN 'message_not_found'; END IF;
  IF m.kind <> 'destination_arrival_customer' THEN RETURN 'kind_not_allowed'; END IF;
  IF m.status <> 'sending' THEN RETURN 'message_not_sending'; END IF;
  IF m.claim_token IS DISTINCT FROM p_claim_token THEN RETURN 'claim_mismatch'; END IF;
  -- the lease is judged on the SAME clock the ledger uses (p_now: the sender's clock, as in claim/mark/finish)
  IF m.lease_until IS NULL OR m.lease_until <= p_now THEN RETURN 'lease_expired'; END IF;
  IF m.conversation_id IS DISTINCT FROM p_conversation_id THEN RETURN 'conversation_mismatch'; END IF;
  IF m.template_name IS DISTINCT FROM p_template_name THEN RETURN 'template_mismatch'; END IF;
  IF m.template_language IS DISTINCT FROM p_template_language THEN RETURN 'language_mismatch'; END IF;
  IF m.wamid IS NOT NULL OR m.message_row_id IS NOT NULL THEN RETURN 'previous_send_evidence'; END IF;

  SELECT c.contact_id INTO v_contact FROM public.conversations c WHERE c.id = p_conversation_id AND c.account_id = p_account_id;
  IF v_contact IS DISTINCT FROM p_contact_id THEN RETURN 'contact_mismatch'; END IF;
  SELECT ct.blocked INTO v_blocked FROM public.contacts ct WHERE ct.id = p_contact_id AND ct.account_id = p_account_id;
  IF NOT FOUND OR COALESCE(v_blocked, FALSE) THEN RETURN 'contact_blocked'; END IF;
  SELECT i.id, i.value INTO v_identity, v_identity_value FROM public.contact_identities i
   WHERE i.account_id = p_account_id AND i.contact_id = p_contact_id AND i.kind = 'bsuid' AND i.superseded_at IS NULL;
  IF v_identity IS NULL THEN RETURN 'no_active_bsuid'; END IF;
  -- the identity the transport is about to use is the ACTIVE one, byte for byte
  IF v_identity_value IS DISTINCT FROM p_bsuid THEN RETURN 'identity_mismatch'; END IF;

  SELECT * INTO sh FROM public.order_shipments s WHERE s.order_id = m.order_id AND s.account_id = p_account_id;
  -- only an ACTIVE tracking at En destino: delivered, stopped (suspended) and requires_attention are all refused
  IF NOT FOUND OR sh.logistic_status IS DISTINCT FROM 'at_destination' OR sh.tracking_state IS DISTINCT FROM 'active'
     OR sh.destination_episode IS DISTINCT FROM m.destination_episode THEN RETURN 'not_at_destination'; END IF;
  IF EXISTS (SELECT 1 FROM public.order_admin_closures a WHERE a.order_id = m.order_id) THEN RETURN 'order_closed'; END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.order_id = m.order_id AND x.account_id = p_account_id) THEN RETURN 'order_cancelled'; END IF;

  -- idempotency per arrival episode, and no equivalent notice already given by a person or another automation since the arrival
  IF EXISTS (SELECT 1 FROM public.order_shipment_messages x WHERE x.order_id = m.order_id AND x.destination_episode = m.destination_episode AND x.kind = m.kind
               AND x.id <> m.id AND x.status IN ('sent', 'sending', 'uncertain')) THEN RETURN 'duplicate_risk'; END IF;
  IF EXISTS (SELECT 1 FROM public.messages x WHERE x.conversation_id = p_conversation_id AND x.template_name = ANY (st.allowed_templates)
               AND x.created_at >= COALESCE(sh.destination_entered_at, m.created_at)) THEN RETURN 'equivalent_notice_exists'; END IF;

  -- the authorization: open, not expired, not revoked, and BOUND to exactly this notice
  SELECT * INTO au FROM public.bsuid_logistics_authorizations a
   WHERE a.message_id = p_message_id AND a.account_id = p_account_id AND a.consumed_at IS NULL AND a.revoked_at IS NULL FOR UPDATE;
  IF NOT FOUND OR au.expires_at <= now() THEN RETURN 'not_authorized'; END IF;
  IF au.kind IS DISTINCT FROM m.kind OR au.order_id IS DISTINCT FROM m.order_id OR au.conversation_id IS DISTINCT FROM p_conversation_id OR au.contact_id IS DISTINCT FROM p_contact_id
     OR au.template_name IS DISTINCT FROM p_template_name OR au.template_language IS DISTINCT FROM p_template_language THEN RETURN 'authorization_binding_mismatch'; END IF;
  IF au.identity_id IS DISTINCT FROM v_identity THEN RETURN 'identity_changed'; END IF;
  -- anything written in the conversation after the authorization was created (an agent's free text included) invalidates it: a person looks again
  IF EXISTS (SELECT 1 FROM public.messages x WHERE x.conversation_id = p_conversation_id AND x.sender_type <> 'customer' AND x.created_at > au.created_at) THEN RETURN 'conversation_changed'; END IF;

  IF (SELECT count(*) FROM public.bsuid_logistics_authorizations a WHERE a.account_id = p_account_id AND a.consumed_at > now() - interval '1 hour') >= st.max_per_hour THEN
    RETURN 'rate_limited';
  END IF;

  -- consumed atomically; a failed Meta call after this point does NOT give it back (authorize again, explicitly)
  UPDATE public.bsuid_logistics_authorizations a SET consumed_at = now(), consumed_claim_token = p_claim_token, consumed_attempt = m.attempt WHERE a.id = au.id AND a.consumed_at IS NULL AND a.revoked_at IS NULL;
  IF NOT FOUND THEN RETURN 'not_authorized'; END IF;

  INSERT INTO public.contact_identity_audit (account_id, contact_id, event, origin, detail)
  VALUES (p_account_id, p_contact_id, 'logistics_notice_allowed', 'logistics_notice',
          jsonb_build_object('message_id', p_message_id, 'authorization_id', au.id, 'template', left(p_template_name, 60), 'language', left(p_template_language, 12), 'identity_id', v_identity, 'attempt', m.attempt));
  RETURN 'ok';
END;
$$;

REVOKE ALL ON FUNCTION public.bsuid_logistics_authorize(UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.bsuid_logistics_revoke_open(UUID) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.bsuid_logistics_send_check(UUID, UUID, UUID, UUID, TEXT, TEXT, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bsuid_logistics_authorize(UUID, UUID, TEXT, INTEGER, BOOLEAN, TEXT) TO service_role;
GRANT EXECUTE ON FUNCTION public.bsuid_logistics_revoke_open(UUID) TO service_role;
GRANT EXECUTE ON FUNCTION public.bsuid_logistics_send_check(UUID, UUID, UUID, UUID, TEXT, TEXT, UUID, TEXT, TIMESTAMPTZ) TO service_role;
