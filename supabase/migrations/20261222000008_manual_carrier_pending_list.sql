-- WACRM / Other agencies: distinct list of non-finalized manual orders.
-- Intentionally bypasses confirmed_orders_visible_from and list exclusions ONLY
-- for explicitly configured manual tracking. This does not modify Shalom
-- list functions, RLS, statuses or paid/confirmed orders.
-- Not applied: local isolated QA and explicit production approval required.
BEGIN;

CREATE OR REPLACE FUNCTION public.pending_manual_carrier_order_ids(
  p_account_id uuid,
  p_cursor_at timestamptz DEFAULT NULL,
  p_cursor_id uuid DEFAULT NULL,
  p_page_limit integer DEFAULT 26
)
RETURNS TABLE(order_id uuid, manual_agency_name text, confirmed_at timestamptz, manual_packaging_status text)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path=public
AS $$
  SELECT o.id, tm.manual_agency_name, o.confirmed_at, p.status
  FROM public.order_tracking_modes AS tm
  JOIN public.order_confirmations AS o
    ON o.id=tm.order_id AND o.account_id=tm.account_id
  LEFT JOIN public.order_manual_carrier_packaging AS p
    ON p.order_id=tm.order_id AND p.account_id=tm.account_id
  WHERE tm.account_id=p_account_id
    AND tm.tracking_mode='manual'
    AND public.order_logistics_access(p_account_id)
    AND p.status IS DISTINCT FROM 'finalized'
    AND (
      p_cursor_at IS NULL
      OR o.confirmed_at < p_cursor_at
      OR (o.confirmed_at = p_cursor_at AND o.id < p_cursor_id)
    )
  ORDER BY o.confirmed_at DESC, o.id DESC
  LIMIT LEAST(GREATEST(COALESCE(p_page_limit,26),1),51)
$$;
ALTER FUNCTION public.pending_manual_carrier_order_ids(uuid,timestamptz,uuid,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.pending_manual_carrier_order_ids(uuid,timestamptz,uuid,integer)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.pending_manual_carrier_order_ids(uuid,timestamptz,uuid,integer)
  TO authenticated,service_role;

COMMENT ON FUNCTION public.pending_manual_carrier_order_ids(uuid,timestamptz,uuid,integer) IS
 'Logistics-only pending manual agency orders. Independent of the confirmed list cutoff and UI exclusions; finalized orders disappear but are retained. SECURITY INVOKER uses caller RLS.';

COMMIT;
