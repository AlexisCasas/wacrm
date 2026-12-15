-- BSUID-SEND-01: manual template sends to phone-hidden WhatsApp contacts.
-- Apply only after reviewing account-specific activation. No policy enabled by this migration.
-- Existing manual text/media within 24h retain migration 080 semantics.
ALTER TABLE public.bsuid_pilot_scopes
  ADD COLUMN IF NOT EXISTS agents_manual_templates_enabled boolean NOT NULL DEFAULT false;

-- Each approval reserves ONE attempted send, even if the downstream Meta call fails.
-- This is intentional: no infinite retries on rejected recipients.
CREATE OR REPLACE FUNCTION public.bsuid_manual_template_send_check(
  p_account_id uuid,
  p_contact_id uuid
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER SET search_path = public, extensions
AS $$
DECLARE
  v_allowed boolean := false;
  v_blocked boolean := false;
  v_count integer;
BEGIN
  IF p_account_id IS NULL OR p_contact_id IS NULL THEN RETURN false; END IF;
  -- A single lock prevents concurrent sends from exceeding the per-contact cap.
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'bsuid_manual_template:' || p_account_id::text || ':' || p_contact_id::text, 0
  ));
  SELECT c.blocked INTO v_blocked
    FROM public.contacts c
   WHERE c.id = p_contact_id AND c.account_id = p_account_id;
  IF NOT FOUND OR coalesce(v_blocked, false) THEN RETURN false; END IF;
  SELECT true INTO v_allowed
    FROM public.whatsapp_config w
    JOIN public.bsuid_pilot_scopes s
      ON s.account_id = w.account_id
     AND s.phone_number_id = w.phone_number_id
     AND s.waba_id = w.waba_id
   WHERE w.account_id = p_account_id
     AND s.enabled
     AND s.agents_manual_templates_enabled
   LIMIT 1;
  IF NOT coalesce(v_allowed, false) THEN RETURN false; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.contact_identities i
     WHERE i.account_id = p_account_id AND i.contact_id = p_contact_id
       AND i.kind = 'bsuid' AND i.superseded_at IS NULL
  ) THEN RETURN false; END IF;
  SELECT count(*) INTO v_count FROM public.contact_identity_audit a
   WHERE a.account_id = p_account_id
     AND a.contact_id = p_contact_id
     AND a.event = 'manual_template_attempt_allowed'
     AND a.created_at > now() - interval '1 hour';
  IF v_count >= 12 THEN RETURN false; END IF;
  INSERT INTO public.contact_identity_audit (account_id, contact_id, event, origin, detail)
  VALUES (p_account_id, p_contact_id, 'manual_template_attempt_allowed', 'manual_reply',
    jsonb_build_object('kind', 'template', 'attempt_in_hour', v_count + 1));
  RETURN true;
END;
$$;
REVOKE ALL ON FUNCTION public.bsuid_manual_template_send_check(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bsuid_manual_template_send_check(uuid, uuid) TO service_role;

-- Activation is deliberate and account-scoped. Operator must verify the exact scope:
-- UPDATE public.bsuid_pilot_scopes SET agents_manual_templates_enabled = true
-- WHERE account_id = '<ACCOUNT_UUID>' AND phone_number_id = '<PHONE_NUMBER_ID>'
--   AND waba_id = '<WABA_ID>' AND enabled = true;
-- Immediate kill-switch:
-- UPDATE public.bsuid_pilot_scopes SET agents_manual_templates_enabled = false
-- WHERE account_id = '<ACCOUNT_UUID>';
