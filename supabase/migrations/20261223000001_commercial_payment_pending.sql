-- Inert until a send_message node explicitly opts in. No existing payment/order state is modified.
CREATE TABLE public.commercial_payment_pending (
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  sent_at timestamptz NOT NULL,
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (account_id, conversation_id),
  CONSTRAINT commercial_payment_pending_positive_ttl CHECK (expires_at > sent_at)
);
CREATE INDEX commercial_payment_pending_expiry_idx ON public.commercial_payment_pending (account_id, expires_at);
ALTER TABLE public.commercial_payment_pending ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commercial_payment_pending FROM anon, authenticated;
GRANT SELECT ON public.commercial_payment_pending TO authenticated;
-- Membership check as SECURITY DEFINER (same convention as is_account_member): the policy must not depend on the
-- caller's own privileges on public.profiles, which differ between a clean replay and the production grants.
CREATE OR REPLACE FUNCTION public.can_view_commercial_payment_pending(p_account_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.user_id = auth.uid()
      AND p.account_id = p_account_id
      AND p.operational_role IN ('commercial', 'supervisor')
  );
$$;
ALTER FUNCTION public.can_view_commercial_payment_pending(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.can_view_commercial_payment_pending(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_view_commercial_payment_pending(uuid) TO authenticated, service_role;
-- Writes only via service_role after the Flow successfully sends a text message.
CREATE POLICY commercial_payment_pending_read ON public.commercial_payment_pending
FOR SELECT TO authenticated USING (public.can_view_commercial_payment_pending(account_id));
