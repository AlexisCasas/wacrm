-- SHALOM-VR: Logistics may replace a wrong voucher of a PROCESSED order that never had a packaging step
-- (packaging_mode = 'voucher_direct'), as long as the guide number and code stay the same.
-- Since SHALOM-PACK-SKIP every validated voucher goes straight to ready_for_dispatch, so the Supervisor-only rule
-- for that state left Logistics unable to replace any new voucher.
-- Unchanged: standard (packed) orders, guide changes, destination and recipient changes stay Supervisor-only.
-- No table, column, grant or data change. CREATE OR REPLACE keeps owner and grants.

CREATE OR REPLACE FUNCTION public.stage_shalom_voucher_replacement(p_account uuid, p_actor uuid, p_order uuid, p_candidate_id uuid, p_request_key text, p_reason text, p_storage_path text, p_filename text, p_mime text, p_size bigint, p_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor_name text := public.order_logistics_actor(p_account, p_actor);
  v_role public.operational_role_enum;
  v_status text;
  v_current uuid;
  v_current_hash text;
  v_shipment record;
  v_existing public.order_voucher_replacement_candidates%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

  IF NOT COALESCE((SELECT shalom_voucher_replacement_enabled
                    FROM public.order_logistics_settings WHERE account_id = p_account), false) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'feature_disabled');
  END IF;
  IF p_candidate_id IS NULL OR p_reason NOT IN ('not_found', 'wrong_destination', 'customer_change', 'other')
     OR p_reason IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$'
     OR p_mime IS NULL OR p_mime NOT IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')
     OR p_size IS NULL OR p_size < 1 OR p_size > 8388608
     OR p_hash IS NULL OR p_hash !~ '^[0-9a-f]{64}$'
     OR p_filename IS NULL OR p_filename !~ '^[A-Za-z0-9_.-]{1,200}$'
     OR p_storage_path IS DISTINCT FROM format('account-%s/orders/%s/vouchers/%s/%s',
                                                 p_account, p_order, p_candidate_id, p_filename) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_candidate');
  END IF;

  -- A retry of the same intent is idempotent, and never creates a second row.
  SELECT * INTO v_existing FROM public.order_voucher_replacement_candidates
   WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.order_id IS DISTINCT FROM p_order OR v_existing.reason IS DISTINCT FROM p_reason
       OR v_existing.content_hash IS DISTINCT FROM p_hash THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'request_key_conflict');
    END IF;
    RETURN jsonb_build_object('ok', true, 'created', false, 'candidate_id', v_existing.id);
  END IF;

  IF COALESCE((SELECT tracking_mode FROM public.order_tracking_modes
                WHERE account_id = p_account AND order_id = p_order), 'shalom') <> 'shalom' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_shalom');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations WHERE account_id = p_account AND order_id = p_order) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'cancelled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_finalizations
              WHERE account_id = p_account AND order_id = p_order AND cleared_at IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'finalized');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries WHERE account_id = p_account AND order_id = p_order) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manually_delivered');
  END IF;

  SELECT status, voucher_document_id INTO v_status, v_current
    FROM public.order_logistics WHERE order_id = p_order AND account_id = p_account;
  IF v_status IS NULL OR v_status NOT IN ('voucher_validated', 'packing', 'ready_for_dispatch')
     OR v_current IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'unsupported_state');
  END IF;
  SELECT content_hash INTO v_current_hash FROM public.order_documents
   WHERE id = v_current AND account_id = p_account AND order_id = p_order
     AND kind = 'voucher' AND status = 'validated';
  IF v_current_hash IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'no_current_voucher');
  END IF;
  IF v_current_hash = p_hash THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'same_as_current');
  END IF;

  SELECT operational_role INTO v_role FROM public.profiles
    WHERE account_id = p_account AND user_id = p_actor;
  IF v_status = 'ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor'
     AND NOT (v_role IS NOT DISTINCT FROM 'logistics' AND EXISTS (SELECT 1 FROM public.order_logistics
                 WHERE account_id = p_account AND order_id = p_order AND packaging_mode = 'voucher_direct')) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'supervisor_required');
  END IF;
  SELECT tracking_state, logistic_status INTO v_shipment FROM public.order_shipments
    WHERE account_id = p_account AND order_id = p_order;
  IF v_shipment.tracking_state IN ('stopped', 'delivered')
     OR v_shipment.logistic_status IN ('delivered', 'in_transit', 'at_destination')
     OR (v_shipment.tracking_state IS NOT NULL AND v_shipment.tracking_state NOT IN ('active', 'requires_attention')) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'tracking_closed');
  END IF;

  IF EXISTS (SELECT 1 FROM public.order_template_dispatches
              WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed', 'sending', 'uncertain'))
     OR EXISTS (SELECT 1 FROM public.order_customer_template_dispatches
              WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed', 'sending', 'uncertain'))
     OR EXISTS (SELECT 1 FROM public.order_shipment_voucher_messages
              WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed', 'sending', 'uncertain')) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'message_in_flight');
  END IF;

  IF EXISTS (SELECT 1 FROM public.order_voucher_replacement_candidates
              WHERE order_id = p_order AND status = 'pending_review') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'pending_exists');
  END IF;

  INSERT INTO public.order_voucher_replacement_candidates
    (id, account_id, order_id, replaces_document_id, reason, request_key,
     storage_path, original_filename, mime_type, size_bytes, content_hash, created_by)
  VALUES (p_candidate_id, p_account, p_order, v_current, p_reason, p_request_key,
          p_storage_path, p_filename, p_mime, p_size, p_hash, p_actor);
  RETURN jsonb_build_object('ok', true, 'created', true, 'candidate_id', p_candidate_id);
END;
$function$;

CREATE OR REPLACE FUNCTION public.review_shalom_voucher_replacement(p_account uuid, p_actor uuid, p_order uuid, p_candidate uuid, p_number text, p_code text, p_destination text, p_dni text, p_expected_version integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor text := public.order_logistics_actor(p_account, p_actor);
  v_candidate public.order_voucher_replacement_candidates%ROWTYPE;
  v_log public.order_logistics%ROWTYPE;
  v_role public.operational_role_enum;
  v_shipping public.order_shipments%ROWTYPE;
  v_current_destination text;
  v_current_dni text;
  v_recipient_changed boolean;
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
       OR p_destination IS NULL OR length(btrim(p_destination)) NOT BETWEEN 1 AND 150
       OR p_dni IS NULL OR p_dni !~ '^[0-9]{8,12}$' THEN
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
  IF v_log.status='ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor'
     AND NOT (v_role IS NOT DISTINCT FROM 'logistics' AND v_log.packaging_mode IS NOT DISTINCT FROM 'voucher_direct') THEN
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
     v_candidate.reviewed_destination, v_candidate.reviewed_dni) IS DISTINCT FROM (p_number,p_code,btrim(p_destination),p_dni);
  v_current_dni := public.order_vr_recipient_dni(p_account,p_order,v_candidate.replaces_document_id);
  v_recipient_changed := v_current_dni IS NOT NULL AND v_current_dni <> p_dni;
  IF NOT v_changed THEN
    RETURN jsonb_build_object('ok',true,'changed',false,'row_version',v_candidate.row_version,'recipient_changed',v_recipient_changed,
      'destination_changed',btrim(p_destination) IS DISTINCT FROM btrim(v_current_destination));
  END IF;
  UPDATE public.order_voucher_replacement_candidates
     SET reviewed_guide_number=p_number,reviewed_guide_code=p_code,reviewed_destination=btrim(p_destination),reviewed_dni=p_dni,
         reviewed_by=p_actor,reviewed_at=clock_timestamp(),row_version=row_version+1
   WHERE id=v_candidate.id;
  INSERT INTO public.order_voucher_replacement_events
       (account_id,order_id,candidate_id,event_type,actor_user_id,detail)
  VALUES(p_account,p_order,p_candidate,CASE WHEN v_candidate.reviewed_at IS NULL THEN 'reviewed' ELSE 'revised' END,p_actor,
         jsonb_build_object('guide_fingerprint',left(md5(p_number || '|' || p_code),12),
           'destination_changed',btrim(p_destination) IS DISTINCT FROM btrim(v_current_destination),
           'recipient_changed',v_recipient_changed));
  RETURN jsonb_build_object('ok',true,'changed',true,'row_version',v_candidate.row_version+1,'recipient_changed',v_recipient_changed,
     'destination_changed',btrim(p_destination) IS DISTINCT FROM btrim(v_current_destination));
END;
$function$;

CREATE OR REPLACE FUNCTION public.activate_shalom_voucher_replacement(p_account uuid, p_actor uuid, p_order uuid, p_candidate uuid, p_expected_candidate_version integer, p_expected_logistics_version integer, p_expected_shipment_version integer DEFAULT NULL::integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
 v_actor text := public.order_logistics_actor(p_account,p_actor);
 v_role public.operational_role_enum;
 c public.order_voucher_replacement_candidates%ROWTYPE;
 l public.order_logistics%ROWTYPE;
 s public.order_shipments%ROWTYPE;
 old_doc public.order_documents%ROWTYPE;
 v_destination text;
 v_notice uuid;
 v_destination_change boolean := false;
 v_destination_authorization public.order_voucher_destination_authorizations%ROWTYPE;
 v_edit jsonb;
 v_prev_dni text;
 v_recipient_change boolean := false;
 v_recipient_authorization public.order_voucher_recipient_authorizations%ROWTYPE;
 v_fields jsonb := '{}'::jsonb;
 v_version integer;
 v_s_version integer;
 v_expected_new_ship_version integer;
 v_shipment_out jsonb;
 v_guide_changed boolean := false;
BEGIN
 PERFORM public.order_logistics_require_order(p_account,p_order);
 PERFORM public.order_payments_lock(p_order);
 PERFORM public.order_logistics_lock(p_order);
 PERFORM public.order_shipments_lock(p_order);

 IF NOT COALESCE((SELECT shalom_voucher_replacement_enabled FROM public.order_logistics_settings
                   WHERE account_id=p_account),false) THEN
   RETURN jsonb_build_object('ok',false,'reason','feature_disabled');
 END IF;
 IF NOT COALESCE((SELECT shalom_tracking_enabled FROM public.order_shipment_settings
                   WHERE account_id=p_account),false) THEN
   RETURN jsonb_build_object('ok',false,'reason','tracking_disabled');
 END IF;
 IF coalesce((SELECT tracking_mode FROM public.order_tracking_modes
              WHERE order_id=p_order AND account_id=p_account),'shalom') <> 'shalom' THEN
   RETURN jsonb_build_object('ok',false,'reason','not_shalom');
 END IF;
 SELECT * INTO c FROM public.order_voucher_replacement_candidates
  WHERE account_id=p_account AND order_id=p_order AND id=p_candidate FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 SELECT * INTO l FROM public.order_logistics
  WHERE account_id=p_account AND order_id=p_order FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','missing_logistics'); END IF;

 -- Replay is harmless even with an old expected_version and never resends Meta.
 IF c.status='approved' AND l.voucher_document_id=c.id AND
    EXISTS (SELECT 1 FROM public.order_voucher_replacement_activations a
            WHERE a.account_id=p_account AND a.order_id=p_order
              AND a.candidate_id=c.id AND a.new_document_id=c.id) THEN
   RETURN jsonb_build_object('ok',true,'changed',false,'activated',true,
     'document_id',c.id,'logistics_version',l.version,'notice_pending',
     NOT EXISTS(SELECT 1 FROM public.order_customer_template_dispatches d
                 WHERE d.account_id=p_account AND d.order_id=p_order
                   AND d.kind='voucher' AND d.voucher_document_id=c.id AND d.status='sent'));
 END IF;
 IF c.status<>'pending_review' THEN
   RETURN jsonb_build_object('ok',false,'reason','candidate_closed');
 END IF;
 IF p_expected_candidate_version IS DISTINCT FROM c.row_version OR
    p_expected_logistics_version IS DISTINCT FROM l.version THEN
   RETURN jsonb_build_object('ok',false,'reason','stale');
 END IF;
 IF c.reviewed_at IS NULL OR c.reviewed_by IS NULL OR
    c.reviewed_guide_number !~ '^[0-9]{6,12}$' OR
    c.reviewed_guide_code !~ '^[A-Z0-9]{3,6}$' OR
    c.reviewed_destination IS NULL OR c.reviewed_destination='' OR
    c.reviewed_dni IS NULL THEN
   RETURN jsonb_build_object('ok',false,'reason','review_required');
 END IF;
 IF l.voucher_document_id IS DISTINCT FROM c.replaces_document_id OR
    l.status NOT IN ('voucher_validated','packing','ready_for_dispatch') THEN
   RETURN jsonb_build_object('ok',false,'reason','stale_voucher');
 END IF;
 SELECT operational_role INTO v_role FROM public.profiles
  WHERE account_id=p_account AND user_id=p_actor;
 IF l.status='ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor'
    AND NOT (v_role IS NOT DISTINCT FROM 'logistics' AND l.packaging_mode IS NOT DISTINCT FROM 'voucher_direct') THEN
   RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
 END IF;
 SELECT * INTO old_doc FROM public.order_documents
  WHERE id=l.voucher_document_id AND account_id=p_account AND order_id=p_order
    AND kind='voucher' AND status='validated' FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','stale_voucher'); END IF;
 IF old_doc.content_hash=c.content_hash THEN
   RETURN jsonb_build_object('ok',false,'reason','same_as_current');
 END IF;
 SELECT destination INTO v_destination FROM public.order_confirmations
  WHERE account_id=p_account AND id=p_order;
 -- New destination requires an exact, still-current SUPERVISOR authorization.
 -- Never accept a browser-provided approval flag or a stale authorization.
 IF btrim(c.reviewed_destination) IS DISTINCT FROM btrim(v_destination) THEN
   -- Preserve VR04's existing fail-closed rejection when the gate is OFF.
   IF NOT COALESCE((SELECT shalom_voucher_destination_change_enabled
                    FROM public.order_logistics_settings WHERE account_id=p_account),false) THEN
     RETURN jsonb_build_object('ok',false,'reason','destination_change_requires_separate_approval');
   END IF;
   IF v_role IS DISTINCT FROM 'supervisor' THEN
     RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
   END IF;
   IF char_length(btrim(c.reviewed_destination)) NOT BETWEEN 1 AND 150 THEN
     RETURN jsonb_build_object('ok',false,'reason','invalid_destination');
   END IF;
   v_destination_change := true;
 END IF;
 -- A different recipient identity needs its own, still-current SUPERVISOR authorization.
 v_prev_dni := public.order_vr_recipient_dni(p_account,p_order,old_doc.id);
 IF v_prev_dni IS NOT NULL AND v_prev_dni <> c.reviewed_dni THEN
   IF v_role IS DISTINCT FROM 'supervisor' THEN
     RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
   END IF;
   v_recipient_change := true;
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_cancellations WHERE account_id=p_account AND order_id=p_order)
    OR EXISTS(SELECT 1 FROM public.order_finalizations WHERE account_id=p_account AND order_id=p_order AND cleared_at IS NULL)
    OR EXISTS(SELECT 1 FROM public.order_manual_deliveries WHERE account_id=p_account AND order_id=p_order) THEN
   RETURN jsonb_build_object('ok',false,'reason','order_closed');
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_template_dispatches
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
    OR EXISTS(SELECT 1 FROM public.order_customer_template_dispatches
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
    OR EXISTS(SELECT 1 FROM public.order_shipment_voucher_messages
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain')) THEN
   RETURN jsonb_build_object('ok',false,'reason','message_in_flight');
 END IF;
 SELECT * INTO s FROM public.order_shipments
  WHERE account_id=p_account AND order_id=p_order FOR UPDATE;
 IF FOUND THEN
   IF s.tracking_state NOT IN ('active','requires_attention') OR
      s.logistic_status IN ('in_transit','at_destination','delivered') OR
      s.suspended_at IS NOT NULL OR s.claim_token IS NOT NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','tracking_advanced');
   END IF;
   IF p_expected_shipment_version IS DISTINCT FROM s.identifier_version THEN
     RETURN jsonb_build_object('ok',false,'reason','stale_guide');
   END IF;
   v_guide_changed := (s.tracking_number,s.tracking_code) IS DISTINCT FROM
       (c.reviewed_guide_number,c.reviewed_guide_code);
 ELSE
   IF p_expected_shipment_version IS NOT NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','stale_guide');
   END IF;
 END IF;
 -- Logistics replaces the FILE of a processed order only: registering or changing
 -- its guide stays a Supervisor operation.
 IF l.status='ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor' AND
    (s.id IS NULL OR v_guide_changed) THEN
   RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
 END IF;
 -- A valid authorization is bound to the exact candidate review, prior and
 -- proposed destinations, logistics version and carrier identifier version.
 IF v_destination_change THEN
   SELECT a.* INTO v_destination_authorization
     FROM public.order_voucher_destination_authorizations a
    WHERE a.account_id=p_account AND a.order_id=p_order AND a.candidate_id=c.id
      AND a.candidate_version=c.row_version AND a.logistics_version=l.version
      AND a.shipment_version IS NOT DISTINCT FROM s.identifier_version
      AND a.previous_destination IS NOT DISTINCT FROM btrim(v_destination)
      AND a.new_destination=btrim(c.reviewed_destination)
    ORDER BY a.authorized_at DESC LIMIT 1;
   IF NOT FOUND THEN
     RETURN jsonb_build_object('ok',false,'reason','destination_change_requires_separate_approval');
   END IF;
 END IF;
 IF v_recipient_change THEN
   SELECT a.* INTO v_recipient_authorization
     FROM public.order_voucher_recipient_authorizations a
    WHERE a.account_id=p_account AND a.order_id=p_order AND a.candidate_id=c.id
      AND a.candidate_version=c.row_version AND a.logistics_version=l.version
      AND a.shipment_version IS NOT DISTINCT FROM s.identifier_version
      AND a.previous_dni=v_prev_dni AND a.new_dni=c.reviewed_dni
    ORDER BY a.authorized_at DESC LIMIT 1;
   IF NOT FOUND THEN
     RETURN jsonb_build_object('ok',false,'reason','recipient_change_requires_separate_approval');
   END IF;
 END IF;
 PERFORM public.order_shipments_guide_lock(p_account,c.reviewed_guide_number,c.reviewed_guide_code);
 IF public.order_shipments_guide_in_use(p_account,p_order,c.reviewed_guide_number,c.reviewed_guide_code) THEN
   RETURN jsonb_build_object('ok',false,'reason','guide_in_use');
 END IF;
 -- Existing sent proof (possibly the root of an earlier chain) stays tied
 -- to its ORIGINAL voucher. Never manufacture a 'sent' row for V2.
 IF l.ready_via_voucher_dispatch_id IS NOT NULL THEN
   -- The direct-processing proof is always its ORIGINAL sent notice.
   SELECT d.id INTO v_notice FROM public.order_customer_template_dispatches d
   LEFT JOIN public.messages m ON m.id=d.message_row_id
   WHERE d.id=l.ready_via_voucher_dispatch_id AND d.account_id=p_account AND d.order_id=p_order
     AND d.kind='voucher' AND d.status='sent' AND m.status IS DISTINCT FROM 'failed';
   IF v_notice IS NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','historical_notice_missing');
   END IF;
 ELSE
   SELECT d.id INTO v_notice FROM public.order_customer_template_dispatches d
   LEFT JOIN public.messages m ON m.id=d.message_row_id
   WHERE d.account_id=p_account AND d.order_id=p_order
     AND d.voucher_document_id=old_doc.id AND d.kind='voucher' AND d.status='sent'
     AND m.status IS DISTINCT FROM 'failed' LIMIT 1;
   IF v_notice IS NULL THEN
     SELECT a.legacy_notice_id INTO v_notice FROM public.order_voucher_replacement_activations a
     WHERE a.account_id=p_account AND a.order_id=p_order AND a.new_document_id=old_doc.id
     ORDER BY a.activated_at DESC LIMIT 1;
   END IF;
 END IF;
 SELECT COALESCE(MAX(x.version),0)+1 INTO v_version FROM public.order_documents x
 WHERE x.account_id=p_account AND x.order_id=p_order AND x.kind='voucher';
 v_expected_new_ship_version := CASE WHEN s.id IS NULL THEN NULL
                                    WHEN v_guide_changed THEN s.identifier_version+1
                                    ELSE s.identifier_version END;

 -- Reuse the existing audited order-editor transaction; if any following
 -- document, guide or guard fails, THIS order edit and its audit roll back.
 -- Only an authorized destination and/or recipient DNI are sent to it, so the
 -- order never keeps offering a replaced identity to later notices.
 IF v_destination_change THEN
   v_fields := v_fields || jsonb_build_object('destination',btrim(c.reviewed_destination));
 END IF;
 IF v_recipient_change AND c.reviewed_dni IS DISTINCT FROM
    (SELECT o.dni FROM public.order_confirmations o WHERE o.account_id=p_account AND o.id=p_order) THEN
   v_fields := v_fields || jsonb_build_object('dni',c.reviewed_dni);
 END IF;
 IF v_fields <> '{}'::jsonb THEN
   v_edit := public.edit_order_confirmation(
      p_account,p_actor,p_order,v_fields,
      left('SHALOM-VR voucher ' || c.id::text || ': ' ||
        concat_ws(' / ',v_destination_authorization.reason,v_recipient_authorization.reason),300));
   IF (v_edit->>'ok') IS DISTINCT FROM 'true' OR (v_edit->>'changed') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION 'order edit refused during voucher activation' USING ERRCODE='55000';
   END IF;
 END IF;

 -- Only service_role can invoke this RPC; direct browser writes cannot create
 -- an activation, promote a candidate or open the logistics guard exemption.
 UPDATE public.order_voucher_replacement_candidates
   SET status='approved',approved_by=p_actor,approved_at=clock_timestamp(),row_version=row_version+1
 WHERE id=c.id;
 UPDATE public.order_documents SET status='superseded' WHERE id=old_doc.id;
 INSERT INTO public.order_documents (
    id,account_id,order_id,kind,status,association,version,request_key,storage_bucket,storage_path,
    original_filename,mime_type,size_bytes,content_hash,source,ocr_status,
    reviewed_data,reviewed_by,reviewed_at,validated_by,validated_at,uploaded_by
 ) VALUES(
    c.id,p_account,p_order,'voucher','validated','direct',v_version,'vr4-'||c.id::text,
    c.storage_bucket,c.storage_path,c.original_filename,c.mime_type,c.size_bytes,c.content_hash,
    'upload','none',jsonb_build_object('dni',c.reviewed_dni,
      'shalom_number',c.reviewed_guide_number,'shalom_code',c.reviewed_guide_code),
    c.reviewed_by,c.reviewed_at,p_actor,clock_timestamp(),c.created_by
 );

 -- FK to the new validated document now exists. This authorization record
 -- must be present before the tightly scoped logistics UPDATE trigger runs.
 INSERT INTO public.order_voucher_replacement_activations
   (account_id,order_id,candidate_id,previous_document_id,new_document_id,
    legacy_notice_id,old_identifier_version,new_identifier_version,activated_by)
 VALUES(p_account,p_order,c.id,old_doc.id,c.id,v_notice,
        s.identifier_version,v_expected_new_ship_version,p_actor)
;

 -- The carrier identifier is corrected before changing the current voucher,
 -- so H1 reconciliation sees an already-matching guide (including manual guides).
 IF s.id IS NOT NULL AND v_guide_changed THEN
   v_shipment_out := public.correct_order_shipment_identifier(
       p_account,p_actor,p_order,c.reviewed_guide_number,c.reviewed_guide_code,s.identifier_version,now());
   IF (v_shipment_out->>'ok') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION 'shipment correction refused: %',v_shipment_out->>'reason' USING ERRCODE='55000';
   END IF;
 END IF;
 UPDATE public.order_logistics SET voucher_document_id=c.id,validated_by=p_actor,
   validated_at=clock_timestamp(),version=version+1
 WHERE account_id=p_account AND order_id=p_order;

 -- For a processed order without a tracking row, ensure the corrected guide
 -- is registered; when H1 already created it, same-guide registration is a no-op.
 IF s.id IS NULL AND l.status='ready_for_dispatch' THEN
   v_shipment_out := public.register_order_shipment(
       p_account,p_actor,p_order,c.reviewed_guide_number,c.reviewed_guide_code,'manual',now());
   IF (v_shipment_out->>'ok') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION 'shipment registration refused: %',v_shipment_out->>'reason' USING ERRCODE='55000';
   END IF;
 END IF;
 SELECT identifier_version INTO v_s_version FROM public.order_shipments
  WHERE account_id=p_account AND order_id=p_order;
 -- The activation record is append-only; we never revise prior evidence.
 INSERT INTO public.order_voucher_replacement_events
  (account_id,order_id,candidate_id,event_type,actor_user_id,detail)
 VALUES(p_account,p_order,c.id,'activated',p_actor,
   jsonb_build_object('previous_document_id',old_doc.id,'new_document_id',c.id,
     'guide_changed',v_guide_changed,'recipient_changed',v_recipient_change,'version',v_version,'historical_notice',v_notice IS NOT NULL));
 RETURN jsonb_build_object('ok',true,'changed',true,'activated',true,'document_id',c.id,
   'logistics_version',l.version+1,'identifier_version',v_s_version,
   'notice_pending',true,'guide_changed',v_guide_changed,
   'destination_changed',v_destination_change,
   'recipient_changed',v_recipient_change);
END;
$function$;
