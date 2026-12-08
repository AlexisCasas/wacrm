-- ============================================================
-- 20261231000001_shalom_voucher_direct_hardening  (SHALOM-PACK-SKIP-01, corrections after the audit)
--
-- Two function bodies, nothing else: no table, column, constraint, trigger, grant, owner or row is touched (CREATE OR REPLACE keeps owner and ACL, so
-- the EXECUTE of wacrm_customer_template_owner granted by 20261230000000 stays).
--
--   1. order_logistics_ready_from_voucher_dispatch: the account switch is no longer read. `packaging_mode` is frozen when the logistics row is
--      created, so the switch only decides which NEW orders are simplified; turning it OFF never strands an order that already is. Every other
--      condition (sent, current validated voucher, voucher_validated, voucher_direct, Shalom, not cancelled) is unchanged.
--   2. start_order_packaging: a 'voucher_direct' Shalom order is refused (`packaging_not_required`). It is the only function that writes
--      order_logistics.status = 'packing'. An order moved to a manual agency (Olva, others) is not affected.
--
-- INERT today: no row has packaging_mode = 'voucher_direct' and the switch is OFF.
-- ============================================================

CREATE OR REPLACE FUNCTION public.order_logistics_ready_from_voucher_dispatch(p_account UUID, p_actor UUID, p_actor_name TEXT, p_dispatch UUID)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  d public.order_customer_template_dispatches%ROWTYPE;
  l public.order_logistics%ROWTYPE;
BEGIN
  SELECT * INTO d FROM public.order_customer_template_dispatches x WHERE x.id = p_dispatch AND x.account_id = p_account;
  IF NOT FOUND OR d.kind <> 'voucher' OR d.status <> 'sent' THEN RETURN FALSE; END IF;

  SELECT * INTO l FROM public.order_logistics x WHERE x.order_id = d.order_id AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND OR l.status <> 'voucher_validated' OR l.packaging_mode <> 'voucher_direct' OR l.voucher_document_id IS DISTINCT FROM d.voucher_document_id THEN
    RETURN FALSE;
  END IF;
  IF COALESCE((SELECT t.tracking_mode FROM public.order_tracking_modes t WHERE t.account_id = p_account AND t.order_id = d.order_id), 'shalom') <> 'shalom' THEN RETURN FALSE; END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = d.order_id) THEN RETURN FALSE; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_documents v WHERE v.id = l.voucher_document_id AND v.account_id = p_account AND v.order_id = d.order_id AND v.kind = 'voucher' AND v.status = 'validated') THEN
    RETURN FALSE;
  END IF;

  UPDATE public.order_logistics
     SET status = 'ready_for_dispatch', ready_via_voucher_dispatch_id = p_dispatch, version = version + 1
   WHERE order_id = d.order_id AND account_id = p_account AND status = 'voucher_validated';
  PERFORM public.order_logistics_log(p_account, d.order_id, d.voucher_document_id, NULL, p_actor, p_actor_name, 'packaging_completed', 'ok', d.attempt, NULL, NULL,
    jsonb_build_object('mode', 'voucher_direct', 'customer_dispatch_id', p_dispatch));
  RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_order_packaging(p_account UUID, p_actor UUID, p_order UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  l public.order_logistics%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);
  SELECT * INTO l FROM public.order_logistics x WHERE x.order_id = p_order FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'voucher_required');
  END IF;
  IF l.status = 'packing' THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', 'packing');
  END IF;
  IF l.status = 'ready_for_dispatch' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_ready');
  END IF;
  IF l.status <> 'voucher_validated' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'voucher_required');
  END IF;
  -- SHALOM-PACK-SKIP-01: a simplified Shalom order has no packaging step.
  IF l.packaging_mode = 'voucher_direct'
     AND COALESCE((SELECT t.tracking_mode FROM public.order_tracking_modes t WHERE t.account_id = p_account AND t.order_id = p_order), 'shalom') = 'shalom' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'packaging_not_required');
  END IF;
  UPDATE public.order_logistics
     SET status = 'packing', packaging_started_at = now(), packaging_started_by = p_actor, version = version + 1
   WHERE order_id = p_order;
  PERFORM public.order_logistics_log(p_account, p_order, NULL, NULL, p_actor, v_name, 'packaging_started', 'ok', NULL, NULL, NULL, '{}'::jsonb);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', 'packing');
END;
$$;
