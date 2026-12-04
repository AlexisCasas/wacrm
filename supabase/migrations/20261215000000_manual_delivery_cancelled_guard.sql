-- ============================================================
-- 20261215000000_manual_delivery_cancelled_guard
--
-- Fase 3 · F3-05B.1: a cancelled order can no longer be registered as delivered by hand.
--
-- CAUSE (reproduced in disposable PostgreSQL by F3-05A, PR #205): mark_order_delivered_manual only asked for "logistics ready_for_dispatch" and "no active Shalom
-- tracking". Cancelling an order stops its tracking and leaves its logistics row as it was, so a cancelled, packed order passed both checks; the delivery was
-- recorded and, with the order fully paid, order_payments_evaluate_finalization marked it finalised (the conversation may go back to Commercial). The
-- BEFORE INSERT guard of the cancellation does not cover order_manual_deliveries.
--
-- FIX: ONE function is replaced, byte for byte as 20261204000021 defines it, plus one check right after the idempotent replay: when order_cancellations has a row for
-- the order the call answers {"ok": false, "reason": "order_cancelled"} (the reason the payment routes already use; the application maps it to HTTP 409). Nothing is
-- written: no delivery, no finalisation, no conversation move, no payment or logistics change, nothing deleted.
-- The check runs AFTER order_payments_lock(p_order), the same advisory lock cancel_order_confirmation takes before it writes, so cancellation and manual delivery are
-- serialised. The reverse order is unchanged: a delivered order is refused by the cancellation with "order_closed".
-- A delivery already recorded keeps answering "changed: false" (idempotent replay, checked first); this file does not touch existing rows.
--
-- NOT in this file: the payment rules (R1), the cancellation or its approval, the agency case (R4), any other function. Additive and re-appliable.
-- ============================================================

CREATE OR REPLACE FUNCTION public.mark_order_delivered_manual(p_account UUID, p_actor UUID, p_order UUID, p_note TEXT DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  v_status TEXT;
  v_ship TEXT;
  v_existing public.order_manual_deliveries%ROWTYPE;
BEGIN
  SELECT * INTO a FROM public.order_payments_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_payments_lock(p_order);
  SELECT * INTO v_existing FROM public.order_manual_deliveries d WHERE d.order_id = p_order;
  IF FOUND THEN RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'delivered_at', v_existing.delivered_at); END IF;
  -- F3-05B.1: a CANCELLED order is never delivered by hand. Read under the same per-order lock (order_payments_lock) that cancel_order_confirmation takes
  -- before it writes the cancellation, so the two operations are serialised: whichever commits first decides, and a delivery that waited sees the cancellation.
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;
  SELECT s.tracking_state INTO v_ship FROM public.order_shipments s WHERE s.order_id = p_order AND s.account_id = p_account;
  IF FOUND AND v_ship IN ('active', 'requires_attention', 'delivered') THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'shalom_tracking_active'); END IF;
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  IF v_status IS DISTINCT FROM 'ready_for_dispatch' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_ready_for_dispatch'); END IF;

  INSERT INTO public.order_manual_deliveries (order_id, account_id, delivered_at, note, delivered_by, delivered_by_name)
  VALUES (p_order, p_account, p_now, NULLIF(left(btrim(p_note), 300), ''), p_actor, a.actor_name);
  PERFORM public.order_payments_log(p_account, p_order, NULL, 'order_delivered_manual', p_actor, a.actor_name, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULLIF(left(btrim(p_note), 300), ''),
    jsonb_build_object('delivered_at', p_now), p_now);
  IF EXISTS (SELECT 1 FROM public.order_financials f WHERE f.order_id = p_order) THEN
    PERFORM public.order_payments_evaluate_finalization(p_account, p_order, p_actor, a.actor_name, p_now);
  END IF;
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'delivered_at', p_now);
END;
$$;
ALTER FUNCTION public.mark_order_delivered_manual(UUID, UUID, UUID, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.mark_order_delivered_manual(UUID, UUID, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.mark_order_delivered_manual(UUID, UUID, UUID, TEXT, TIMESTAMPTZ) TO service_role;
