-- OLVA-INT-02. Forward-only compatibility patch over the 17 reviewed manual-carrier migrations.
-- Per order: logistics (when needed) -> payments (when needed) -> shipment -> guide.
-- CREATE OR REPLACE preserves the original function identities and execution grants.
BEGIN;

-- Manual vouchers do not reserve Shalom identifiers for the rest of the account.
CREATE OR REPLACE FUNCTION public.order_shipments_guide_in_use(p_account UUID, p_order UUID, p_number TEXT, p_code TEXT)
RETURNS BOOLEAN
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (
      SELECT 1 FROM public.order_shipments x
       WHERE x.account_id = p_account AND x.tracking_number = p_number AND x.tracking_code = p_code AND x.order_id <> p_order
         AND x.tracking_state <> 'stopped'
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = x.order_id AND c.account_id = p_account)
    ) OR EXISTS (
      SELECT 1 FROM public.order_documents o
        JOIN public.order_logistics l ON l.voucher_document_id = o.id AND l.account_id = o.account_id AND l.order_id = o.order_id
       LEFT JOIN public.order_tracking_modes tm ON tm.account_id = o.account_id AND tm.order_id = o.order_id
       WHERE tm.tracking_mode IS DISTINCT FROM 'manual'
         AND o.account_id = p_account AND o.kind = 'voucher' AND o.status = 'validated' AND o.order_id <> p_order
         AND btrim(o.reviewed_data ->> 'shalom_number') = p_number AND upper(btrim(o.reviewed_data ->> 'shalom_code')) = p_code
         AND NOT EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = o.order_id AND c.account_id = p_account)
    )
$$;

-- An explicit manual mode is a normal exclusion, including during reconciliation.
-- With no guide in the result, H1 acquires no guide lock and does not write a shipment or skip event.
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

-- Shared fence for mode selection and shipment INSERT. No shipment path acquires logistics after shipment.
CREATE OR REPLACE FUNCTION public.configure_order_tracking_mode(
  p_account uuid, p_actor uuid, p_order uuid, p_mode text, p_manual_agency_name text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_name text;
  v_status text;
  v_started timestamptz;
  v_old_mode text;
  v_old_agency text;
  v_agency text := NULLIF(btrim(p_manual_agency_name), '');
BEGIN
  v_actor_name := public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  IF p_mode IS NULL OR p_mode NOT IN ('shalom', 'manual') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_mode');
  END IF;
  IF p_mode = 'manual' AND (v_agency IS NULL OR char_length(v_agency) > 120 OR v_agency ~ '[[:cntrl:]]') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_agency');
  END IF;
  IF p_mode = 'shalom' AND p_manual_agency_name IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'agency_not_allowed_for_shalom');
  END IF;

  PERFORM public.order_logistics_lock(p_order);
  -- Share the shipment fence with both registration paths, before reading either state.
  PERFORM public.order_shipments_lock(p_order);
  SELECT l.status, l.packaging_started_at INTO v_status, v_started
    FROM public.order_logistics l
   WHERE l.order_id = p_order AND l.account_id = p_account FOR UPDATE;
  IF v_started IS NOT NULL OR v_status IN ('packing', 'ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'packaging_already_started');
  END IF;
  -- Never switch a tracking mode over an already registered Shalom shipment.
  IF EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.order_id = p_order AND s.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'shipment_already_registered');
  END IF;

  SELECT tracking_mode, manual_agency_name INTO v_old_mode, v_old_agency
    FROM public.order_tracking_modes
   WHERE account_id = p_account AND order_id = p_order FOR UPDATE;
  v_old_mode := COALESCE(v_old_mode, 'shalom');
  -- Avoid a nested CASE/THEN inside PL/pgSQL's IF condition:
  -- compare the normalized agency directly without changing semantics.
  IF v_old_mode = p_mode AND (
    (p_mode = 'manual' AND v_old_agency IS NOT DISTINCT FROM v_agency)
    OR (p_mode = 'shalom' AND v_old_agency IS NULL)
  ) THEN
    RETURN jsonb_build_object('ok', true, 'changed', false, 'tracking_mode', v_old_mode);
  END IF;

  INSERT INTO public.order_tracking_modes (account_id, order_id, tracking_mode, manual_agency_name, configured_by)
  VALUES (p_account, p_order, p_mode, CASE WHEN p_mode = 'manual' THEN v_agency ELSE NULL END, p_actor)
  ON CONFLICT (account_id, order_id) DO UPDATE
    SET tracking_mode = EXCLUDED.tracking_mode,
        manual_agency_name = EXCLUDED.manual_agency_name,
        configured_by = EXCLUDED.configured_by,
        configured_at = now();

  INSERT INTO public.order_tracking_mode_events
    (account_id, order_id, actor_user_id, previous_mode, new_mode, previous_agency_name, new_agency_name)
  VALUES (p_account, p_order, p_actor, v_old_mode, p_mode, v_old_agency,
          CASE WHEN p_mode = 'manual' THEN v_agency ELSE NULL END);
  RETURN jsonb_build_object('ok', true, 'changed', true, 'tracking_mode', p_mode);
END;
$$;

-- Preserve the guard function, SQLSTATE, owner and grants.
CREATE OR REPLACE FUNCTION public.reject_shalom_shipment_for_manual_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Fence direct INSERT as well as both RPC paths before testing cancellation or guide reuse.
  PERFORM public.order_payments_lock(NEW.order_id);
  PERFORM public.order_shipments_lock(NEW.order_id);
  IF EXISTS (
    SELECT 1
      FROM public.order_tracking_modes tm
     WHERE tm.account_id = NEW.account_id
       AND tm.order_id = NEW.order_id
       AND tm.tracking_mode = 'manual'
  ) THEN
    RAISE EXCEPTION 'manual_tracking_disallows_shalom_shipment'
      USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;

-- Run before cancellation, manual delivery and guide uniqueness. Rebuild in
-- this order so the compatibility patch can follow a disposable H1 rollback/reapply.
DROP TRIGGER IF EXISTS trg_reject_shalom_shipment_for_manual_order ON public.order_shipments;
DROP TRIGGER IF EXISTS order_aa_reject_shalom_shipment_for_manual_order ON public.order_shipments;
CREATE TRIGGER order_aa_reject_shalom_shipment_for_manual_order
  BEFORE INSERT ON public.order_shipments
  FOR EACH ROW EXECUTE FUNCTION public.reject_shalom_shipment_for_manual_order();

-- Keep the explicit Shalom RPC contract and acquire the payment fence before the shipment fence.
CREATE OR REPLACE FUNCTION public.register_order_shipment(
  p_account UUID, p_actor UUID, p_order UUID, p_number TEXT, p_code TEXT, p_source TEXT DEFAULT 'manual', p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_shipments_actor(p_account, p_actor, FALSE);
  v_number TEXT := btrim(p_number);
  v_code TEXT := upper(btrim(p_code));
  s public.order_shipments%ROWTYPE;
  v_status TEXT;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  -- Match H1 and serialize the INSERT with cancellation and manual delivery.
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_shipments_lock(p_order);
  IF v_number !~ '^[0-9]{6,12}$' OR v_code !~ '^[A-Z0-9]{3,6}$' OR p_source NOT IN ('manual', 'ocr_prefill') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_identifier');
  END IF;

  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order;
  IF FOUND THEN
    IF s.tracking_number = v_number AND s.tracking_code = v_code THEN
      RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'shipment_id', s.id, 'identifier_version', s.identifier_version);
    END IF;
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_registered');
  END IF;

  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  IF v_status IS DISTINCT FROM 'ready_for_dispatch' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_ready_for_dispatch');
  END IF;

  INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by)
  VALUES (p_order, p_account, v_number, v_code, p_source, p_now, p_actor)
  RETURNING * INTO s;

  PERFORM public.order_shipments_log(p_account, p_order, 'shipment_registered', NULL, NULL, 1, p_actor, v_name,
    jsonb_build_object('source', p_source, 'number', public.order_shipments_mask(v_number), 'code', public.order_shipments_mask(v_code),
                       'hash', left(md5(v_number || '|' || v_code), 12)));
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'shipment_id', s.id, 'identifier_version', 1);
END;
$$;

COMMENT ON FUNCTION public.reject_shalom_shipment_for_manual_order() IS
  'Rejects Shalom shipment INSERT for manual orders; shares the shipment advisory lock with mode configuration.';

COMMIT;
