-- SHALOM-VR-07 (QA-01 findings). Two fixes on top of VR-02..VR-06; nothing else changes.
--  1) The destination-authorization audit rejected EVERY delete, so removing an account or an order with an authorization failed in the
--     ON DELETE CASCADE. It now follows the rule of the other logistics audit tables: UPDATE never; DELETE only when the owning account or
--     order is itself being removed. A direct delete (or a candidate delete) while the order exists is still refused.
--  2) The review accepted a destination of 200 characters while the order editor and the authorization stop at 150. Review and table now use 150.
CREATE OR REPLACE FUNCTION public.order_vr_destination_audit_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path=public AS $$
BEGIN
 IF TG_OP='UPDATE' OR public.order_logistics_history_protected(OLD.account_id,OLD.order_id) THEN
   RAISE EXCEPTION 'voucher destination approvals are append-only' USING ERRCODE='42501';
 END IF;
 RETURN OLD;
END $$;
ALTER FUNCTION public.order_vr_destination_audit_guard() OWNER TO postgres;

ALTER TABLE public.order_voucher_replacement_candidates
  DROP CONSTRAINT IF EXISTS order_voucher_replacement_destination_length,
  ADD CONSTRAINT order_voucher_replacement_destination_length
    CHECK (reviewed_destination IS NULL OR char_length(btrim(reviewed_destination)) BETWEEN 1 AND 150);

CREATE OR REPLACE FUNCTION public.review_shalom_voucher_replacement(
 p_account uuid, p_actor uuid, p_order uuid, p_candidate uuid,
 p_number text, p_code text, p_destination text, p_expected_version integer
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_actor text := public.order_logistics_actor(p_account, p_actor);
  v_candidate public.order_voucher_replacement_candidates%ROWTYPE;
  v_log public.order_logistics%ROWTYPE;
  v_role public.operational_role_enum;
  v_shipping public.order_shipments%ROWTYPE;
  v_current_destination text;
  v_changed boolean;
BEGIN
  PERFORM public.order_logistics_require_order(p_account,p_order);
  PERFORM public.order_logistics_lock(p_order);
  IF NOT coalesce((SELECT shalom_voucher_replacement_enabled FROM public.order_logistics_settings
                    WHERE account_id=p_account),false) THEN
     RETURN jsonb_build_object('ok',false,'reason','feature_disabled');
  END IF;
  IF p_candidate IS NULL OR p_number IS NULL OR p_number !~ '^[0-9]{6,12}$'
       OR p_code IS NULL OR p_code !~ '^[A-Z0-9]{3,6}$'
       OR p_destination IS NULL OR length(btrim(p_destination)) NOT BETWEEN 1 AND 150 THEN
     RETURN jsonb_build_object('ok',false,'reason','invalid_identifiers');
  END IF;
  SELECT * INTO v_candidate FROM public.order_voucher_replacement_candidates
    WHERE account_id=p_account AND order_id=p_order AND id=p_candidate FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
  IF v_candidate.status <> 'pending_review' THEN RETURN jsonb_build_object('ok',false,'reason','candidate_closed'); END IF;
  IF p_expected_version IS DISTINCT FROM v_candidate.row_version THEN
    RETURN jsonb_build_object('ok',false,'reason','stale','row_version',v_candidate.row_version);
  END IF;
  SELECT * INTO v_log FROM public.order_logistics
    WHERE account_id=p_account AND order_id=p_order;
  IF NOT FOUND OR v_log.voucher_document_id IS DISTINCT FROM v_candidate.replaces_document_id THEN
    RETURN jsonb_build_object('ok',false,'reason','stale_voucher');
  END IF;
  IF v_log.status NOT IN ('voucher_validated','packing','ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok',false,'reason','unsupported_state');
  END IF;
  SELECT operational_role INTO v_role FROM public.profiles WHERE account_id=p_account AND user_id=p_actor;
  IF v_log.status='ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor' THEN
    RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
  END IF;
  IF coalesce((SELECT tracking_mode FROM public.order_tracking_modes
    WHERE account_id=p_account AND order_id=p_order),'shalom') <> 'shalom' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_shalom');
  END IF;
  IF EXISTS(SELECT 1 FROM public.order_cancellations WHERE account_id=p_account AND order_id=p_order)
     OR EXISTS(SELECT 1 FROM public.order_finalizations WHERE account_id=p_account AND order_id=p_order AND cleared_at IS NULL)
     OR EXISTS(SELECT 1 FROM public.order_manual_deliveries WHERE account_id=p_account AND order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','order_closed');
  END IF;
  SELECT * INTO v_shipping FROM public.order_shipments WHERE account_id=p_account AND order_id=p_order;
  IF v_shipping.tracking_state IN ('stopped','delivered') OR v_shipping.logistic_status IN ('in_transit','at_destination','delivered') THEN
    RETURN jsonb_build_object('ok',false,'reason','tracking_advanced');
  END IF;
  IF EXISTS(SELECT 1 FROM public.order_template_dispatches
       WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
     OR EXISTS(SELECT 1 FROM public.order_customer_template_dispatches
       WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
     OR EXISTS(SELECT 1 FROM public.order_shipment_voucher_messages
       WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain')) THEN
     RETURN jsonb_build_object('ok',false,'reason','message_in_flight');
  END IF;
  PERFORM public.order_shipments_guide_lock(p_account,p_number,p_code);
  IF public.order_shipments_guide_in_use(p_account,p_order,p_number,p_code) THEN
    RETURN jsonb_build_object('ok',false,'reason','guide_in_use');
  END IF;
  SELECT destination INTO v_current_destination FROM public.order_confirmations
    WHERE account_id=p_account AND id=p_order;
  v_changed := (v_candidate.reviewed_guide_number, v_candidate.reviewed_guide_code,
     v_candidate.reviewed_destination) IS DISTINCT FROM (p_number,p_code,btrim(p_destination));
  IF NOT v_changed THEN
    RETURN jsonb_build_object('ok',true,'changed',false,'row_version',v_candidate.row_version,
      'destination_changed',btrim(p_destination) IS DISTINCT FROM btrim(v_current_destination));
  END IF;
  UPDATE public.order_voucher_replacement_candidates
     SET reviewed_guide_number=p_number,reviewed_guide_code=p_code,reviewed_destination=btrim(p_destination),
         reviewed_by=p_actor,reviewed_at=clock_timestamp(),row_version=row_version+1
   WHERE id=v_candidate.id;
  INSERT INTO public.order_voucher_replacement_events
       (account_id,order_id,candidate_id,event_type,actor_user_id,detail)
  VALUES(p_account,p_order,p_candidate,CASE WHEN v_candidate.reviewed_at IS NULL THEN 'reviewed' ELSE 'revised' END,p_actor,
         jsonb_build_object('guide_fingerprint',left(md5(p_number || '|' || p_code),12),
           'destination_changed',btrim(p_destination) IS DISTINCT FROM btrim(v_current_destination)));
  RETURN jsonb_build_object('ok',true,'changed',true,'row_version',v_candidate.row_version+1,
     'destination_changed',btrim(p_destination) IS DISTINCT FROM btrim(v_current_destination));
END;
$$;
ALTER FUNCTION public.review_shalom_voucher_replacement(uuid,uuid,uuid,uuid,text,text,text,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.review_shalom_voucher_replacement(uuid,uuid,uuid,uuid,text,text,text,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.review_shalom_voucher_replacement(uuid,uuid,uuid,uuid,text,text,text,integer) TO service_role;
