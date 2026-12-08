-- POST-FIX-02: the "Pago pendiente" badge is visible to the account owner and admins of THAT account, plus operational
-- Comercial and Supervisor of that account (Logística alone, members without a role, and other accounts never).
-- Same function, same signature, same privileges: REPLACE only widens the membership test. The effective permission is the UNION of the
-- account role (profiles.account_role owner/admin) and the operational role (commercial/supervisor). No write privilege changes (service role only).
-- Compatible with the running image a3aab7a1 (it never calls this function directly; it only reads the table through RLS).
BEGIN;
CREATE OR REPLACE FUNCTION public.can_view_commercial_payment_pending(p_account_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.user_id = auth.uid()
      AND p.account_id = p_account_id
      AND (p.operational_role IN ('commercial', 'supervisor') OR p.account_role IN ('owner', 'admin'))
  );
$$;
ALTER FUNCTION public.can_view_commercial_payment_pending(uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.can_view_commercial_payment_pending(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_view_commercial_payment_pending(uuid) TO authenticated, service_role;
COMMIT;
