-- SHALOM-FIX-C: a bounded two-hour preference for due transit/destination guides.
-- The age bonus bounds postponement of other due guides; no extra API calls.
CREATE OR REPLACE FUNCTION public.claim_shipment_polls(
  p_limit INTEGER DEFAULT 5, p_lease_seconds INTEGER DEFAULT 600, p_order UUID DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_rows JSONB;
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 OR p_lease_seconds IS NULL OR p_lease_seconds < 5 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  WITH picked AS (
    SELECT s.id, s.next_poll_at, s.next_poll_at - CASE WHEN s.logistic_status IN ('in_transit', 'at_destination') THEN interval '2 hours' ELSE interval '0' END AS priority_at
      FROM public.order_shipments s
      JOIN public.order_shipment_settings st ON st.account_id = s.account_id AND st.shalom_tracking_enabled
      JOIN public.order_integration_settings ois ON ois.account_id = s.account_id AND ois.logistics_mvp_enabled
     WHERE s.tracking_state = 'active'
       AND s.next_poll_at IS NOT NULL AND s.next_poll_at <= p_now
       AND (s.lease_until IS NULL OR s.lease_until < p_now)
       AND (st.credentials_paused_until IS NULL OR st.credentials_paused_until <= p_now)
       AND (p_order IS NULL OR s.order_id = p_order)
     ORDER BY priority_at, s.next_poll_at, s.id
     LIMIT p_limit
     FOR UPDATE OF s SKIP LOCKED
  ), claimed AS (
    UPDATE public.order_shipments s SET claim_token = gen_random_uuid(), lease_until = p_now + make_interval(secs => p_lease_seconds)
      FROM picked WHERE s.id = picked.id
    RETURNING s.id, s.order_id, s.account_id, s.tracking_number, s.tracking_code, s.identifier_version, s.claim_token, s.first_failure_at,
              s.consecutive_failures, s.logistic_status
  )
  SELECT COALESCE(jsonb_agg(to_jsonb(c) - 'id' ORDER BY p.priority_at, p.next_poll_at, p.id), '[]'::jsonb) INTO v_rows FROM claimed c JOIN picked p ON p.id = c.id;
  RETURN v_rows;
END;
$$;
ALTER FUNCTION public.claim_shipment_polls(INTEGER, INTEGER, UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.claim_shipment_polls(INTEGER, INTEGER, UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_shipment_polls(INTEGER, INTEGER, UUID, TIMESTAMPTZ) TO service_role;

