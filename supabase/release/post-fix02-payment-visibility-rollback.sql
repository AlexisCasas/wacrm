-- RECOVERY SQL (not a migration): restores the 20261223000001 definition (commercial|supervisor only). Owner/admin lose the badge; nothing else changes.
BEGIN;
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
COMMIT;
