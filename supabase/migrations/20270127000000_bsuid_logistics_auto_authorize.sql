-- SHALOM-P05-D: AUTOMATIC authorization with a hard cap, for the logistics notice to a BSUID-only contact (builds on 20270126000000).
--
-- Today every notice needs an operator to authorize it (after a person reads the conversation). This adds an OPT-IN mode, OFF by default per account
-- (bsuid_logistics_settings.auto_authorize): when the send check finds no usable authorization, it creates one itself IF and only if nobody but the
-- customer has written in the conversation since the notice was due. Every other control is unchanged and still applies: binding to kind/template/
-- language/conversation/contact/identity, claim token and live lease, active tracking at En destino, no closure/cancellation, no equivalent or duplicate
-- notice, single use, and the per-account hourly cap (max_per_hour, serialized by the advisory lock).
-- Additive: one column with a safe default and a replaced function; nothing is enabled by applying it.
-- Rollback (evidence kept): UPDATE public.bsuid_logistics_settings SET auto_authorize = false, enabled = false; SELECT public.bsuid_logistics_revoke_open(<account>);
-- the previous function body is in 20270126000000 and may be re-applied; no table or audit row is dropped.

ALTER TABLE public.bsuid_logistics_settings ADD COLUMN IF NOT EXISTS auto_authorize BOOLEAN NOT NULL DEFAULT FALSE;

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
  v_auto BOOLEAN := FALSE;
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
  IF NOT FOUND OR au.expires_at <= now() THEN
    -- AUTOMATIC MODE (off by default, per account): when there is no usable authorization, one is created here, only if NOBODY but the customer has
    -- written in the conversation since the notice was due (no agent text, no template, no flow). Everything below (binding, claim, lease, identity,
    -- order state, hourly cap, single use) applies unchanged, so this is the manual path with the human review replaced by a strict rule.
    IF NOT st.auto_authorize THEN RETURN 'not_authorized'; END IF;
    -- single use per ATTEMPT: an authorization already consumed for this attempt means a send was allowed; a second worker with the same claim never gets a new one
    IF EXISTS (SELECT 1 FROM public.bsuid_logistics_authorizations a WHERE a.message_id = p_message_id AND a.consumed_at IS NOT NULL AND a.consumed_attempt IS NOT DISTINCT FROM m.attempt) THEN RETURN 'not_authorized'; END IF;
    IF EXISTS (SELECT 1 FROM public.messages x WHERE x.conversation_id = p_conversation_id AND x.sender_type <> 'customer'
                 AND x.created_at >= COALESCE(sh.destination_entered_at, m.created_at)) THEN RETURN 'auto_not_eligible'; END IF;
    UPDATE public.bsuid_logistics_authorizations a SET revoked_at = now() WHERE a.message_id = p_message_id AND a.consumed_at IS NULL AND a.revoked_at IS NULL;
    INSERT INTO public.bsuid_logistics_authorizations (account_id, message_id, kind, order_id, conversation_id, contact_id, identity_id, template_name, template_language, free_text_reviewed, expires_at, created_by, note)
    VALUES (p_account_id, p_message_id, m.kind, m.order_id, p_conversation_id, p_contact_id, v_identity, m.template_name, m.template_language, FALSE, now() + interval '5 minutes', 'auto', 'automatic: no outbound message by anyone but the customer')
    RETURNING * INTO au;
    v_auto := TRUE;
  END IF;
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
          jsonb_build_object('message_id', p_message_id, 'authorization_id', au.id, 'template', left(p_template_name, 60), 'language', left(p_template_language, 12), 'identity_id', v_identity, 'attempt', m.attempt, 'mode', CASE WHEN v_auto THEN 'auto' ELSE 'manual' END));
  RETURN 'ok';
END;
$$;

REVOKE ALL ON FUNCTION public.bsuid_logistics_send_check(UUID, UUID, UUID, UUID, TEXT, TEXT, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bsuid_logistics_send_check(UUID, UUID, UUID, UUID, TEXT, TEXT, UUID, TEXT, TIMESTAMPTZ) TO service_role;
