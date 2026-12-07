-- Historical recovery only: administratively closed orders are no longer eligible. The live path (p_historical = false) is unchanged.
-- Body = 20261222000017 plus one clause. Idempotent. NOT applied to production; needs its own approval.
-- Rollback: scripts/ops/shalom-historical/rollback-exclude-admin-closed.sql
CREATE OR REPLACE FUNCTION public.order_shipments_classify_voucher(p_account UUID, p_order UUID, p_historical BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  d public.order_documents%ROWTYPE;
  s public.order_shipments%ROWTYPE;
  g RECORD;
  v_status TEXT;
  v_out JSONB;
  v_in_use BOOLEAN;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account) THEN
    RETURN jsonb_build_object('outcome', 'order_not_found');
  END IF;
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  SELECT x.* INTO d FROM public.order_logistics l
    JOIN public.order_documents x ON x.id = l.voucher_document_id AND x.account_id = l.account_id AND x.order_id = l.order_id
   WHERE l.order_id = p_order AND l.account_id = p_account AND x.kind = 'voucher' AND x.status = 'validated';
  IF d.id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'no_validated_voucher', 'logistics_status', v_status);
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
     WHERE tm.account_id = p_account AND tm.order_id = p_order AND tm.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('outcome', 'manual_tracking', 'document_id', d.id, 'logistics_status', v_status);
  END IF;
  SELECT * INTO g FROM public.order_shipments_voucher_guide(d.reviewed_data);
  v_out := jsonb_build_object('document_id', d.id, 'logistics_status', v_status, 'number', g.guide_number, 'code', g.guide_code);

  IF NOT COALESCE((SELECT i.logistics_mvp_enabled FROM public.order_integration_settings i WHERE i.account_id = p_account), FALSE)
     OR NOT COALESCE((SELECT t.shalom_tracking_enabled FROM public.order_shipment_settings t WHERE t.account_id = p_account), FALSE) THEN
    RETURN v_out || jsonb_build_object('outcome', 'account_disabled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'cancelled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.order_id = p_order AND f.account_id = p_account AND f.cleared_at IS NULL) THEN
    RETURN v_out || jsonb_build_object('outcome', 'finalized');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.order_id = p_order AND m.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'manually_delivered');
  END IF;
  -- an order a person closed administratively is finished business: the historical recovery must not bring its guide back
  IF p_historical AND EXISTS (SELECT 1 FROM public.order_admin_closures a WHERE a.order_id = p_order AND a.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'admin_closed');
  END IF;
  IF p_historical AND EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions e WHERE e.order_id = p_order AND e.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'list_excluded');
  END IF;
  IF g.guide_state <> 'ok' THEN
    RETURN v_out || jsonb_build_object('outcome', g.guide_state);
  END IF;

  -- the same guide on another live order of the SAME account (tracked, or on its validated voucher): never resolved by picking one
  v_in_use := public.order_shipments_guide_in_use(p_account, p_order, g.guide_number, g.guide_code);

  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order AND x.account_id = p_account;
  IF s.id IS NOT NULL THEN
    v_out := v_out || jsonb_build_object('identifier_version', s.identifier_version, 'suspended', s.suspended_at IS NOT NULL);
    IF s.tracking_state = 'stopped' THEN
      RETURN v_out || jsonb_build_object('outcome', 'tracking_closed');
    END IF;
    IF s.tracking_number = g.guide_number AND s.tracking_code = g.guide_code THEN
      RETURN v_out || jsonb_build_object('outcome', 'already_tracked');
    END IF;
    IF s.tracking_state = 'delivered' THEN
      RETURN v_out || jsonb_build_object('outcome', 'tracking_closed');
    END IF;
    IF v_in_use THEN
      RETURN v_out || jsonb_build_object('outcome', 'guide_in_use');
    END IF;
    -- a guide a PERSON typed is never overwritten by the automation; only a guide that came from a voucher follows its replacement
    IF s.identifier_source <> 'voucher_auto' THEN
      RETURN v_out || jsonb_build_object('outcome', 'identifier_conflict');
    END IF;
  ELSIF v_in_use THEN
    RETURN v_out || jsonb_build_object('outcome', 'guide_in_use');
  END IF;

  IF p_historical AND EXISTS (
      SELECT 1 FROM public.order_documents o
       CROSS JOIN LATERAL public.order_shipments_voucher_guide(o.reviewed_data) og
       WHERE o.account_id = p_account AND o.order_id = p_order AND o.kind = 'voucher' AND o.status = 'pending_review' AND o.id <> d.id
         AND og.guide_state = 'ok' AND (og.guide_number, og.guide_code) IS DISTINCT FROM (g.guide_number, g.guide_code)
    ) THEN
    RETURN v_out || jsonb_build_object('outcome', 'voucher_conflict');
  END IF;

  RETURN v_out || jsonb_build_object('outcome', CASE WHEN s.id IS NULL THEN 'eligible_register' ELSE 'eligible_correct' END);
END;
$$;
ALTER FUNCTION public.order_shipments_classify_voucher(UUID, UUID, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_classify_voucher(UUID, UUID, BOOLEAN) FROM PUBLIC, anon, authenticated, service_role;
