-- ============================================================
-- 20261227000000_shalom_voucher_direct_ready  (SHALOM-PACK-SKIP-01, Mejora 3)
--
-- Simplified packaging for FUTURE Shalom orders only:  pending_voucher -> voucher_validated -> ready_for_dispatch.
-- The successful, customer-visible «Enviar voucher» (order_customer_template_dispatches, kind 'voucher') of a VALIDATED voucher moves the order to
-- ready_for_dispatch in the same transaction that records the send as `sent`. Nothing else changes: the packaging template, its ledger, its
-- RPCs and every existing row stay as they are.
--
-- ADDITIVE and INERT:
--   * order_logistics_settings.shalom_voucher_direct_from  (NULL = OFF, the default for every account). The activation instant of the account.
--   * order_logistics.packaging_mode  ('standard' for every existing row, forever) and order_logistics.ready_via_voucher_dispatch_id.
--   * No row is updated, nothing is backfilled, nothing is deleted. The 222 orders in `packing` and every order that exists before the activation keep
--     the previous flow whatever their state.
--
-- ELIGIBILITY (stable, decided ONCE, when the order_logistics row is created and never again):
--     account switch ON  AND  order_confirmations.created_at >= shalom_voucher_direct_from  AND  the order is tracked by Shalom (no manual agency)
--   An order created before the activation can never become 'voucher_direct', even if its logistics row is created later, and editing the order
--   changes nothing (the mode is a frozen column, guarded by the trigger below).
--
-- ADVANCE (the only new transition): voucher_validated -> ready_for_dispatch, only when ALL hold, evaluated under the order lock:
--     dispatch is kind 'voucher' and `sent` (confirmed send, or confirmed_sent resolution by a person) for the CURRENT validated voucher,
--     packaging_mode = 'voucher_direct', the account switch is still ON, the order is still Shalom, not cancelled, voucher still validated.
--   Failed / uncertain / in-flight sends, an unvalidated voucher, switch OFF, manual agency or a cancelled order: no movement, the dispatch is
--   recorded exactly as before. A repeated send cannot happen (the ledger answers already_sent) and the helper only moves from voucher_validated.
-- ============================================================

-- 1. Switch + frozen mode -------------------------------------------------------------------------------------------------------------------
ALTER TABLE public.order_logistics_settings ADD COLUMN IF NOT EXISTS shalom_voucher_direct_from TIMESTAMPTZ;
COMMENT ON COLUMN public.order_logistics_settings.shalom_voucher_direct_from IS
  'SHALOM-PACK-SKIP-01: NULL = OFF (previous flow for everybody). When set, Shalom orders CREATED at or after this instant skip the packaging step: a successful voucher send makes them ready_for_dispatch. Orders created before it keep the previous flow.';

ALTER TABLE public.order_logistics ADD COLUMN IF NOT EXISTS packaging_mode TEXT NOT NULL DEFAULT 'standard';
ALTER TABLE public.order_logistics ADD COLUMN IF NOT EXISTS ready_via_voucher_dispatch_id UUID REFERENCES public.order_customer_template_dispatches(id);
ALTER TABLE public.order_logistics DROP CONSTRAINT IF EXISTS order_logistics_packaging_mode_check;
ALTER TABLE public.order_logistics ADD CONSTRAINT order_logistics_packaging_mode_check CHECK (packaging_mode IN ('standard', 'voucher_direct'));
COMMENT ON COLUMN public.order_logistics.packaging_mode IS
  'standard (every row that existed before SHALOM-PACK-SKIP-01) | voucher_direct (decided once at INSERT by order_logistics_guard; immutable).';

-- 2. Shape: the previous four shapes are kept VERBATIM; one more is allowed for the direct path ---------------------------------------------
ALTER TABLE public.order_logistics DROP CONSTRAINT IF EXISTS order_logistics_status_shape;
ALTER TABLE public.order_logistics ADD CONSTRAINT order_logistics_status_shape CHECK (
  (
    (
      (status = 'pending_voucher' AND voucher_document_id IS NULL AND evidence_document_id IS NULL AND packaging_started_at IS NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL)
      OR (status = 'voucher_validated' AND voucher_document_id IS NOT NULL AND validated_at IS NOT NULL AND evidence_document_id IS NULL AND packaging_started_at IS NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL)
      OR (status = 'packing' AND voucher_document_id IS NOT NULL AND packaging_started_at IS NOT NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL)
      OR (status = 'ready_for_dispatch' AND voucher_document_id IS NOT NULL AND evidence_document_id IS NOT NULL AND packaging_started_at IS NOT NULL
          AND packaging_completed_at IS NOT NULL AND packaging_completed_by IS NOT NULL AND completed_dispatch_id IS NOT NULL)
    )
    AND ready_via_voucher_dispatch_id IS NULL
  )
  OR (
    status = 'ready_for_dispatch' AND packaging_mode = 'voucher_direct' AND ready_via_voucher_dispatch_id IS NOT NULL
    AND voucher_document_id IS NOT NULL AND validated_at IS NOT NULL
    AND evidence_document_id IS NULL AND packaging_started_at IS NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL
  )
);

-- 3. Guard: the previous function with three additions (marked SPS) --------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.order_logistics_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_order_account UUID;
  v_doc RECORD;
  v_dispatch RECORD;
  v_cd RECORD;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT o.account_id INTO v_order_account FROM public.order_confirmations o WHERE o.id = NEW.order_id;
    IF v_order_account IS DISTINCT FROM NEW.account_id THEN
      RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
    END IF;
    -- SPS: the mode is decided HERE, once, whatever the caller sent.
    IF NEW.ready_via_voucher_dispatch_id IS NOT NULL THEN
      RAISE EXCEPTION 'ready_via_voucher_dispatch_id cannot be set on insert' USING ERRCODE = '22023';
    END IF;
    NEW.packaging_mode := CASE WHEN EXISTS (
        SELECT 1
          FROM public.order_logistics_settings s
          JOIN public.order_confirmations o ON o.id = NEW.order_id AND o.account_id = NEW.account_id
         WHERE s.account_id = NEW.account_id AND s.shalom_voucher_direct_from IS NOT NULL AND o.created_at >= s.shalom_voucher_direct_from
      ) AND COALESCE((SELECT t.tracking_mode FROM public.order_tracking_modes t WHERE t.account_id = NEW.account_id AND t.order_id = NEW.order_id), 'shalom') = 'shalom'
      THEN 'voucher_direct' ELSE 'standard' END;
  ELSE
    IF NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.account_id IS DISTINCT FROM OLD.account_id OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'order_logistics identity is immutable' USING ERRCODE = '42501';
    END IF;
    IF OLD.status = 'ready_for_dispatch' THEN
      RAISE EXCEPTION 'a ready_for_dispatch order is final for PR-04' USING ERRCODE = '42501';
    END IF;
    -- SPS: the mode never changes; the direct link is written only by the voucher_validated -> ready_for_dispatch transition.
    IF NEW.packaging_mode IS DISTINCT FROM OLD.packaging_mode THEN
      RAISE EXCEPTION 'packaging_mode is immutable' USING ERRCODE = '42501';
    END IF;
    IF NEW.ready_via_voucher_dispatch_id IS DISTINCT FROM OLD.ready_via_voucher_dispatch_id AND NOT (
      OLD.status = 'voucher_validated' AND NEW.status = 'ready_for_dispatch' AND NEW.packaging_mode = 'voucher_direct' AND NEW.ready_via_voucher_dispatch_id IS NOT NULL
    ) THEN
      RAISE EXCEPTION 'ready_via_voucher_dispatch_id is only set by the direct transition' USING ERRCODE = '22023';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
      (OLD.status = 'pending_voucher' AND NEW.status = 'voucher_validated')
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'packing')
      OR (OLD.status = 'packing' AND NEW.status = 'ready_for_dispatch')
      -- SPS: the only new transition
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'ready_for_dispatch' AND NEW.packaging_mode = 'voucher_direct' AND NEW.ready_via_voucher_dispatch_id IS NOT NULL)
    ) THEN
      RAISE EXCEPTION 'illegal logistics status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
    IF OLD.status IN ('packing') AND NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id THEN
      RAISE EXCEPTION 'the voucher is frozen once packaging started' USING ERRCODE = '22023';
    END IF;
    IF NEW.version <= OLD.version THEN
      RAISE EXCEPTION 'version must increase' USING ERRCODE = '22023';
    END IF;
  END IF;

  IF NEW.voucher_document_id IS NOT NULL THEN
    SELECT d.account_id, d.order_id, d.kind, d.status INTO v_doc FROM public.order_documents d WHERE d.id = NEW.voucher_document_id;
    IF v_doc.account_id IS DISTINCT FROM NEW.account_id OR v_doc.order_id IS DISTINCT FROM NEW.order_id
       OR v_doc.kind IS DISTINCT FROM 'voucher' OR v_doc.status IS DISTINCT FROM 'validated' THEN
      RAISE EXCEPTION 'voucher does not belong to the order or is not validated' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.evidence_document_id IS NOT NULL THEN
    SELECT d.account_id, d.order_id, d.kind, d.status INTO v_doc FROM public.order_documents d WHERE d.id = NEW.evidence_document_id;
    IF v_doc.account_id IS DISTINCT FROM NEW.account_id OR v_doc.order_id IS DISTINCT FROM NEW.order_id
       OR v_doc.kind IS DISTINCT FROM 'evidence' OR v_doc.status IS DISTINCT FROM 'active' THEN
      RAISE EXCEPTION 'evidence does not belong to the order' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.completed_dispatch_id IS NOT NULL THEN
    SELECT t.account_id, t.order_id, t.status INTO v_dispatch FROM public.order_template_dispatches t WHERE t.id = NEW.completed_dispatch_id;
    IF v_dispatch.account_id IS DISTINCT FROM NEW.account_id OR v_dispatch.order_id IS DISTINCT FROM NEW.order_id OR v_dispatch.status IS DISTINCT FROM 'sent' THEN
      RAISE EXCEPTION 'dispatch does not belong to the order or was not sent' USING ERRCODE = '42501';
    END IF;
  END IF;
  -- SPS: the direct link must be a SENT customer voucher dispatch of THIS order and THIS validated voucher.
  IF NEW.ready_via_voucher_dispatch_id IS NOT NULL THEN
    SELECT t.account_id, t.order_id, t.kind, t.status, t.voucher_document_id INTO v_cd
      FROM public.order_customer_template_dispatches t WHERE t.id = NEW.ready_via_voucher_dispatch_id;
    IF v_cd.account_id IS DISTINCT FROM NEW.account_id OR v_cd.order_id IS DISTINCT FROM NEW.order_id OR v_cd.kind IS DISTINCT FROM 'voucher'
       OR v_cd.status IS DISTINCT FROM 'sent' OR v_cd.voucher_document_id IS DISTINCT FROM NEW.voucher_document_id THEN
      RAISE EXCEPTION 'voucher dispatch does not belong to the order or was not sent' USING ERRCODE = '42501';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_logistics_guard() OWNER TO postgres;

-- 4. The advance (internal; the caller holds the order lock and has just written the dispatch as `sent`) ----------------------------------------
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
  IF NOT EXISTS (SELECT 1 FROM public.order_logistics_settings s WHERE s.account_id = p_account AND s.shalom_voucher_direct_from IS NOT NULL) THEN RETURN FALSE; END IF;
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
ALTER FUNCTION public.order_logistics_ready_from_voucher_dispatch(UUID, UUID, TEXT, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_logistics_ready_from_voucher_dispatch(UUID, UUID, TEXT, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- 5. finish_order_customer_template: identical, plus the advance for a `sent` voucher ---------------------------------------------------------
CREATE OR REPLACE FUNCTION public.finish_order_customer_template(
  p_account UUID,p_actor UUID,p_dispatch UUID,p_outcome TEXT,
  p_message_row UUID DEFAULT NULL,p_wamid TEXT DEFAULT NULL,p_error_code TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account,p_actor);
  v_row public.order_customer_template_dispatches%ROWTYPE;
  v_ready BOOLEAN := FALSE;
BEGIN
  IF p_outcome NOT IN ('sent','failed','uncertain') THEN RAISE EXCEPTION 'invalid_outcome' USING ERRCODE='22023'; END IF;
  -- SPS: order lock BEFORE the dispatch row (the order of every packaging RPC), so the advance cannot deadlock with them.
  SELECT * INTO v_row FROM public.order_customer_template_dispatches WHERE id=p_dispatch AND account_id=p_account;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE='42501'; END IF;
  PERFORM public.order_logistics_lock(v_row.order_id);
  SELECT * INTO v_row FROM public.order_customer_template_dispatches
    WHERE id=p_dispatch AND account_id=p_account FOR UPDATE;
  IF v_row.status NOT IN ('claimed','sending') THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_state','status',v_row.status);
  END IF;
  IF p_outcome IN ('sent','uncertain') AND v_row.status<>'sending' THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_state','status',v_row.status);
  END IF;
  UPDATE public.order_customer_template_dispatches SET
    status=p_outcome,finished_at=now(),message_row_id=COALESCE(p_message_row,message_row_id),
    wamid=COALESCE(p_wamid,wamid),error_code=p_error_code
    WHERE id=p_dispatch;
  IF p_outcome='sent' AND v_row.kind='voucher' THEN
    v_ready := public.order_logistics_ready_from_voucher_dispatch(p_account,p_actor,v_name,p_dispatch);
  END IF;
  RETURN jsonb_build_object('ok',true,'status',p_outcome) || CASE WHEN v_ready THEN jsonb_build_object('order_status','ready_for_dispatch') ELSE '{}'::jsonb END;
END;
$$;
REVOKE ALL ON FUNCTION public.finish_order_customer_template(UUID,UUID,UUID,TEXT,UUID,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.finish_order_customer_template(UUID,UUID,UUID,TEXT,UUID,TEXT,TEXT) TO service_role;

-- 6. resolve_order_customer_template: identical, plus the advance when a person confirms the voucher WAS sent ----------------------------------
CREATE OR REPLACE FUNCTION public.resolve_order_customer_template(
  p_account UUID,p_actor UUID,p_dispatch UUID,p_resolution TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account,p_actor);
  v_row public.order_customer_template_dispatches%ROWTYPE;
  v_ready BOOLEAN := FALSE;
BEGIN
  IF p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') THEN
    RAISE EXCEPTION 'invalid_resolution' USING ERRCODE='22023';
  END IF;
  SELECT * INTO v_row FROM public.order_customer_template_dispatches WHERE id=p_dispatch AND account_id=p_account;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE='42501'; END IF;
  PERFORM public.order_logistics_lock(v_row.order_id);
  SELECT * INTO v_row FROM public.order_customer_template_dispatches WHERE id=p_dispatch AND account_id=p_account FOR UPDATE;
  IF v_row.status<>'uncertain' THEN RETURN jsonb_build_object('ok',false,'reason','not_uncertain'); END IF;
  UPDATE public.order_customer_template_dispatches SET
    status=CASE p_resolution WHEN 'confirmed_sent' THEN 'sent' ELSE 'failed' END,
    resolution=p_resolution,resolved_by=p_actor,resolved_at=now(),finished_at=now(),
    error_code=CASE p_resolution WHEN 'confirmed_sent' THEN NULL ELSE 'confirmed_not_sent' END
    WHERE id=p_dispatch;
  IF p_resolution='confirmed_sent' AND v_row.kind='voucher' THEN
    v_ready := public.order_logistics_ready_from_voucher_dispatch(p_account,p_actor,v_name,p_dispatch);
  END IF;
  RETURN jsonb_build_object('ok',true,'status',CASE p_resolution WHEN 'confirmed_sent' THEN 'sent' ELSE 'failed' END)
    || CASE WHEN v_ready THEN jsonb_build_object('order_status','ready_for_dispatch') ELSE '{}'::jsonb END;
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_order_customer_template(UUID,UUID,UUID,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_order_customer_template(UUID,UUID,UUID,TEXT) TO service_role;
