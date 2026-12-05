-- F3 NR-03 STAGED ONLY: SELECT grants+RLS on the NEW non-pickup case/timeline tables.
-- This file is intentionally outside supabase/migrations and runs only on a
-- GitHub-hosted disposable PostgreSQL transaction with ROLLBACK.
-- Existing order, shipment, Shalom, Olva, payment and packing tables untouched.
CREATE OR REPLACE FUNCTION public.non_pickup_read_access(p_account UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public
AS $$
  SELECT public.order_logistics_access(p_account)
     AND COALESCE((
       SELECT s.enabled FROM public.non_pickup_case_settings s
       WHERE s.account_id = p_account
     ), FALSE)
$$;
ALTER FUNCTION public.non_pickup_read_access(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.non_pickup_read_access(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.non_pickup_read_access(UUID) TO authenticated, service_role;

-- SELECT only. No browser role gets INSERT/UPDATE/DELETE.
GRANT SELECT ON public.non_pickup_cases, public.non_pickup_case_events TO authenticated;
DROP POLICY IF EXISTS non_pickup_cases_select ON public.non_pickup_cases;
CREATE POLICY non_pickup_cases_select ON public.non_pickup_cases
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
DROP POLICY IF EXISTS non_pickup_case_events_select ON public.non_pickup_case_events;
CREATE POLICY non_pickup_case_events_select ON public.non_pickup_case_events
  FOR SELECT TO authenticated USING (public.non_pickup_read_access(account_id));
-- The idempotency ledger is an internal service concern; never client-readable.
