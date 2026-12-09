-- SHALOM-VR-04 integration: processed voucher_direct with original SENT notice.
-- Synthetic rows, disposable Postgres and ROLLBACK. No actual WhatsApp or Shalom.
BEGIN;
DO $$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_log uuid := gen_random_uuid();
  v_sup uuid := gen_random_uuid();
  v_acc uuid;
  v_contact uuid := gen_random_uuid();
  v_conv uuid := gen_random_uuid();
  v_order uuid := gen_random_uuid();
  v_old_doc uuid := gen_random_uuid();
  v_candidate uuid := gen_random_uuid();
  v_destination_candidate uuid := gen_random_uuid();
  v_destination_hash text := encode(sha256(convert_to('ready-destination-corrected-synthetic','UTF8')),'hex');
  v_shipment_version integer;
  v_order_destination text;
  v_dispatch uuid := gen_random_uuid();
  v_manual_dispatch uuid;
  v_log_version integer;
  v_hash_old text := encode(sha256(convert_to('ready-original-synthetic','UTF8')),'hex');
  v_hash_new text := encode(sha256(convert_to('ready-corrected-synthetic','UTF8')),'hex');
  v_out jsonb;
  v_ready boolean;
BEGIN
  INSERT INTO auth.users(id,email) VALUES
     (v_owner,'vr04-ready-owner@example.invalid'),
     (v_log,'vr04-ready-logistics@example.invalid'),
     (v_sup,'vr04-ready-supervisor@example.invalid');
  SELECT account_id INTO v_acc FROM public.profiles WHERE user_id=v_owner;
  IF v_acc IS NULL THEN RAISE EXCEPTION 'fixture account missing'; END IF;
  UPDATE public.profiles SET account_id=v_acc,account_role='agent'
   WHERE user_id IN(v_log,v_sup);
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_log;
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id=v_sup;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
    VALUES(v_acc,true,true,true) ON CONFLICT(account_id)
    DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true;
  INSERT INTO public.order_payment_settings(account_id,order_payments_enabled)
    VALUES(v_acc,true) ON CONFLICT(account_id) DO UPDATE SET order_payments_enabled=true;
  INSERT INTO public.order_shipment_settings(account_id,shalom_tracking_enabled)
    VALUES(v_acc,true) ON CONFLICT(account_id) DO UPDATE SET shalom_tracking_enabled=true;
  INSERT INTO public.order_logistics_settings
    (account_id,shalom_voucher_replacement_enabled,shalom_voucher_direct_from)
    VALUES(v_acc,true,now()-interval '1 day')
    ON CONFLICT(account_id) DO UPDATE SET shalom_voucher_replacement_enabled=true,
      shalom_voucher_direct_from=now()-interval '1 day';
  INSERT INTO public.contacts(id,user_id,account_id,phone,name)
    VALUES(v_contact,v_owner,v_acc,'51990000227','VR04 synthetic');
  INSERT INTO public.conversations(id,user_id,account_id,contact_id)
    VALUES(v_conv,v_owner,v_acc,v_contact);
  INSERT INTO public.order_confirmations
    (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
     seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES(v_order,v_acc,v_conv,'synthetic','900000027','product',1,10,'Lima','seller','seller','vr04-ready','held');

  v_out:=public.register_order_document(v_acc,v_log,v_old_doc,v_order,NULL,'vr04-ready-original',
    format('account-%s/orders/%s/vouchers/%s/original.pdf',v_acc,v_order,v_old_doc),
    'original.pdf','application/pdf',1000,v_hash_old,false);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture voucher upload: %',v_out; END IF;
  v_out:=public.review_order_document(v_acc,v_log,v_old_doc,'validate',NULL,
    '{"shalom_number":"12345700","shalom_code":"XYZ700"}'::jsonb);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR
     (SELECT packaging_mode FROM public.order_logistics WHERE order_id=v_order) <> 'voucher_direct' THEN
    RAISE EXCEPTION 'fixture voucher validation / direct mode: %',v_out;
  END IF;

  -- This is a synthetic SENT ledger fact, NOT a real message to Meta.
  INSERT INTO public.order_customer_template_dispatches
    (id,account_id,order_id,voucher_document_id,kind,status,conversation_id,template_name,
     template_language,actor_user_id,resolution,resolved_by,resolved_at,finished_at)
   VALUES(v_dispatch,v_acc,v_order,v_old_doc,'voucher','sent',v_conv,'synthetic','es',v_log,
      'confirmed_sent',v_log,now(),now());
  v_ready:=public.order_logistics_ready_from_voucher_dispatch(v_acc,v_log,'Synthetic',v_dispatch);
  IF v_ready IS DISTINCT FROM true THEN RAISE EXCEPTION 'direct ready transition blocked'; END IF;
  v_out:=public.register_order_shipment(v_acc,v_log,v_order,'12345700','XYZ700','manual',now());
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'synthetic guide creation failed: %',v_out; END IF;
  PERFORM set_config('request.jwt.claim.sub',v_sup::text,true);
  PERFORM set_config('request.jwt.claims',json_build_object('sub',v_sup::text,'role','authenticated')::text,true);
  IF public.order_voucher_notice_sent(v_acc,v_order) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'old SENT voucher not recognized';
  END IF;

  v_out:=public.stage_shalom_voucher_replacement(v_acc,v_sup,v_order,v_candidate,'vr04-ready-v2',
    'not_found',format('account-%s/orders/%s/vouchers/%s/replacement.pdf',v_acc,v_order,v_candidate),
    'replacement.pdf','application/pdf',1000,v_hash_new);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'supervised staging: %',v_out; END IF;
  v_out:=public.review_shalom_voucher_replacement(v_acc,v_sup,v_order,v_candidate,'12345799','XYZ799','Lima','44556677',1);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'supervised review: %',v_out; END IF;
  SELECT version INTO v_log_version FROM public.order_logistics WHERE order_id=v_order;
  v_out:=public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_candidate,2,v_log_version,1);
  IF (v_out->>'reason') IS DISTINCT FROM 'supervisor_required' THEN
    RAISE EXCEPTION 'non-supervisor activated ready order: %',v_out;
  END IF;
  v_out:=public.activate_shalom_voucher_replacement(v_acc,v_sup,v_order,v_candidate,2,v_log_version,1);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR (v_out->>'notice_pending') IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'supervisor activation: %',v_out;
  END IF;

  IF (SELECT status FROM public.order_logistics WHERE order_id=v_order) <> 'ready_for_dispatch'
     OR (SELECT ready_via_voucher_dispatch_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_dispatch
     OR (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_candidate
     OR (SELECT tracking_number||'/'||tracking_code||'/'||identifier_version
         FROM public.order_shipments WHERE order_id=v_order) IS DISTINCT FROM '12345799/XYZ799/2'
     OR public.order_voucher_notice_sent(v_acc,v_order) IS DISTINCT FROM true THEN
       RAISE EXCEPTION 'ready/processed/guide invariant not preserved';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.order_customer_template_dispatches
     WHERE id=v_dispatch AND voucher_document_id=v_old_doc AND status='sent')
    OR EXISTS(SELECT 1 FROM public.order_customer_template_dispatches
     WHERE order_id=v_order AND voucher_document_id=v_candidate) THEN
     RAISE EXCEPTION 'original notice overwritten or fake V2 send created';
  END IF;
  IF (SELECT legacy_notice_id FROM public.order_voucher_replacement_activations
      WHERE candidate_id=v_candidate) IS DISTINCT FROM v_dispatch THEN
    RAISE EXCEPTION 'historical sent proof missing';
  END IF;
  RAISE NOTICE 'PASS SHALOM-VR-04 READY: Processado, voucher-direct, new guide version and original SENT notice preserved';

  -- VR-05: customer-approved NEW DESTINATION with the order already Procesado.
  -- This uses only synthetic rows inside the enclosing transaction/ROLLBACK.
  SELECT version INTO v_log_version FROM public.order_logistics WHERE order_id=v_order;
  SELECT identifier_version INTO v_shipment_version FROM public.order_shipments WHERE order_id=v_order;
  IF v_shipment_version IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'VR05 fixture guide version'; END IF;
  v_out:=public.stage_shalom_voucher_replacement(
    v_acc,v_sup,v_order,v_destination_candidate,'vr05-destination-v3','customer_change',
    format('account-%s/orders/%s/vouchers/%s/destination.pdf',v_acc,v_order,v_destination_candidate),
    'destination.pdf','application/pdf',1000,v_destination_hash);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'VR05 staging: %',v_out; END IF;
  v_out:=public.review_shalom_voucher_replacement(
    v_acc,v_sup,v_order,v_destination_candidate,'12345888','XYZ888','Huancayo','44556677',1);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'VR05 review: %',v_out; END IF;

  -- Fail-closed when the per-account destination gate is still OFF.
  v_out:=public.authorize_shalom_voucher_destination(
    v_acc,v_sup,v_order,v_destination_candidate,2,v_log_version,v_shipment_version,
    'Cambio solicitado por el cliente y verificado',true);
  IF (v_out->>'reason') IS DISTINCT FROM 'feature_disabled' THEN
    RAISE EXCEPTION 'VR05 default OFF failed: %',v_out;
  END IF;
  UPDATE public.order_logistics_settings
    SET shalom_voucher_destination_change_enabled=true WHERE account_id=v_acc;
  v_out:=public.activate_shalom_voucher_replacement(
    v_acc,v_sup,v_order,v_destination_candidate,2,v_log_version,v_shipment_version);
  IF (v_out->>'reason') IS DISTINCT FROM 'destination_change_requires_separate_approval' THEN
    RAISE EXCEPTION 'VR05 activation without separate approval: %',v_out;
  END IF;
  v_out:=public.authorize_shalom_voucher_destination(
    v_acc,v_log,v_order,v_destination_candidate,2,v_log_version,v_shipment_version,
    'El cliente confirmó cambiar la agencia de destino',true);
  IF (v_out->>'reason') IS DISTINCT FROM 'supervisor_required' THEN
    RAISE EXCEPTION 'VR05 logistics authorized new destination: %',v_out;
  END IF;
  v_out:=public.authorize_shalom_voucher_destination(
    v_acc,v_sup,v_order,v_destination_candidate,2,v_log_version,v_shipment_version,
    'El cliente confirmó cambiar la agencia de destino',false);
  IF (v_out->>'reason') IS DISTINCT FROM 'reason_and_customer_ack_required' THEN
    RAISE EXCEPTION 'VR05 missing customer attestation accepted: %',v_out;
  END IF;
  v_out:=public.authorize_shalom_voucher_destination(
    v_acc,v_sup,v_order,v_destination_candidate,2,v_log_version,v_shipment_version,
    'El cliente confirmó cambiar la agencia de destino',true);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR (v_out->>'changed') IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'VR05 supervisor approval: %',v_out;
  END IF;
  v_out:=public.authorize_shalom_voucher_destination(
    v_acc,v_sup,v_order,v_destination_candidate,2,v_log_version,v_shipment_version,
    'El cliente confirmó cambiar la agencia de destino',true);
  IF (v_out->>'changed') IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'VR05 idempotent authorization replay: %',v_out;
  END IF;
  SELECT destination INTO v_order_destination FROM public.order_confirmations WHERE id=v_order;
  IF v_order_destination <> 'Lima' OR
    (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_candidate THEN
    RAISE EXCEPTION 'VR05 authorization incorrectly applied the destination or voucher';
  END IF;

  -- Re-review invalidates a previous approval bound to candidate row_version.
  v_out:=public.review_shalom_voucher_replacement(
    v_acc,v_sup,v_order,v_destination_candidate,'12345888','XYZ888','Arequipa','44556677',2);
  IF (v_out->>'row_version') IS DISTINCT FROM '3' THEN
    RAISE EXCEPTION 'VR05 version bump after changing reviewed destination: %',v_out;
  END IF;
  v_out:=public.activate_shalom_voucher_replacement(
    v_acc,v_sup,v_order,v_destination_candidate,3,v_log_version,v_shipment_version);
  IF (v_out->>'reason') IS DISTINCT FROM 'destination_change_requires_separate_approval' THEN
    RAISE EXCEPTION 'VR05 stale authorization accepted after new review: %',v_out;
  END IF;
  v_out:=public.authorize_shalom_voucher_destination(
    v_acc,v_sup,v_order,v_destination_candidate,3,v_log_version,v_shipment_version,
    'El cliente ratificó el nuevo destino Arequipa',true);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'VR05 current authorization: %',v_out;
  END IF;

  -- Existing payments/edit gate prevents any edit if not enabled. The failure
  -- must not alter the original voucher, destination or order status.
  UPDATE public.order_payment_settings SET order_payments_enabled=false WHERE account_id=v_acc;
  BEGIN
    PERFORM public.activate_shalom_voucher_replacement(
      v_acc,v_sup,v_order,v_destination_candidate,3,v_log_version,v_shipment_version);
    RAISE EXCEPTION 'VR05 unexpectedly activated without order edit permission';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF (SELECT destination FROM public.order_confirmations WHERE id=v_order) <> 'Lima' OR
     (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_candidate THEN
    RAISE EXCEPTION 'VR05 failure did not preserve original state';
  END IF;
  UPDATE public.order_payment_settings SET order_payments_enabled=true WHERE account_id=v_acc;
  v_out:=public.activate_shalom_voucher_replacement(
    v_acc,v_sup,v_order,v_destination_candidate,3,v_log_version,v_shipment_version);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR (v_out->>'changed') IS DISTINCT FROM 'true'
     OR (v_out->>'destination_changed') IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'VR05 atomic activation: %',v_out;
  END IF;
  IF (SELECT destination FROM public.order_confirmations WHERE id=v_order) <> 'Arequipa'
    OR (SELECT status FROM public.order_logistics WHERE order_id=v_order) <> 'ready_for_dispatch'
    OR (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order)
       IS DISTINCT FROM v_destination_candidate
    OR (SELECT tracking_number||'/'||tracking_code||'/'||identifier_version
        FROM public.order_shipments WHERE order_id=v_order) IS DISTINCT FROM '12345888/XYZ888/3'
    OR public.order_voucher_notice_sent(v_acc,v_order) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'VR05 after activation destination/Processado/guide invariant';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_edits e WHERE e.account_id=v_acc
     AND e.order_id=v_order AND e.changes->'destination'->>'old'='Lima'
     AND e.changes->'destination'->>'new'='Arequipa') THEN
    RAISE EXCEPTION 'VR05 existing order_edits audit was not written';
  END IF;
  IF (SELECT count(*) FROM public.order_voucher_destination_authorizations a
      WHERE a.candidate_id=v_destination_candidate) <> 2 THEN
    RAISE EXCEPTION 'VR05 authorization audit not append-only';
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_customer_template_dispatches d
      WHERE d.order_id=v_order AND d.voucher_document_id=v_destination_candidate) THEN
    RAISE EXCEPTION 'VR05 fake V3 send created';
  END IF;
  RAISE NOTICE 'PASS SHALOM-VR-05 DESTINATION: supervisor approval, stale rejection, rollback, audited atomic edit, Procesado and guide preserved';

  -- VRQ-14: V1 sent and current V3 has NO sent event. The existing manual-send
  -- claim MUST select the currently validated V3, never reuse the historical V1.
  -- No Meta call and no fake status=sent for V3 (this whole QA is ROLLBACK).
  UPDATE public.order_logistics_settings SET
    voucher_customer_template_name='synthetic_voucher',
    voucher_customer_template_language='es'
    WHERE account_id=v_acc;
  v_out:=public.begin_order_customer_template(v_acc,v_sup,v_order,'voucher');
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR
     (v_out->>'voucher_document_id') IS DISTINCT FROM v_destination_candidate::text THEN
    RAISE EXCEPTION 'VRQ14 manual claim did not target current V3: %',v_out;
  END IF;
  v_manual_dispatch:=(v_out->>'dispatch_id')::uuid;
  IF v_manual_dispatch IS NULL OR v_manual_dispatch=v_dispatch OR
     NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches
       WHERE id=v_manual_dispatch AND account_id=v_acc AND order_id=v_order
         AND voucher_document_id=v_destination_candidate AND kind='voucher' AND status='claimed') THEN
    RAISE EXCEPTION 'VRQ14 new manual claim not isolated from historical notice';
  END IF;
  v_out:=public.begin_order_customer_template(v_acc,v_sup,v_order,'voucher');
  IF (v_out->>'reason') IS DISTINCT FROM 'in_progress' OR
     (v_out->>'dispatch_id') IS DISTINCT FROM v_manual_dispatch::text THEN
    RAISE EXCEPTION 'VRQ14 duplicate manual click created or allowed another send: %',v_out;
  END IF;
  IF (SELECT count(*) FROM public.order_customer_template_dispatches
      WHERE account_id=v_acc AND order_id=v_order AND voucher_document_id=v_destination_candidate) <> 1 OR
     EXISTS (SELECT 1 FROM public.order_customer_template_dispatches
      WHERE account_id=v_acc AND order_id=v_order AND voucher_document_id=v_destination_candidate
        AND status IN ('sent','sending','uncertain')) OR
     NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches
      WHERE id=v_dispatch AND voucher_document_id=v_old_doc AND status='sent') OR
     (SELECT status FROM public.order_logistics WHERE order_id=v_order) <> 'ready_for_dispatch' OR
     (SELECT ready_via_voucher_dispatch_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_dispatch THEN
    RAISE EXCEPTION 'VRQ14 history, single current claim or Processado state damaged';
  END IF;
  RAISE NOTICE 'PASS SHALOM-VRQ-14: manually claim CURRENT voucher, V1 sent proof preserved, no auto Meta send, double click blocked';
  -- VRQ-18: a delayed client request must not claim the previous V2 after V3
  -- became current. The new additive trigger fails closed even if a caller
  -- bypasses the RPC; no fabricated outbound message or persisted row.
  BEGIN
    INSERT INTO public.order_customer_template_dispatches
      (account_id,order_id,voucher_document_id,kind,status,conversation_id,
       template_name,template_language,actor_user_id)
    VALUES(v_acc,v_order,v_candidate,'voucher','claimed',v_conv,
      'synthetic_voucher','es',v_sup);
    RAISE EXCEPTION 'VRQ18 stale V2 claim unexpectedly accepted';
  EXCEPTION WHEN check_violation THEN
    IF SQLERRM IS DISTINCT FROM 'stale_customer_voucher' THEN RAISE; END IF;
  END;
  IF EXISTS (SELECT 1 FROM public.order_customer_template_dispatches
     WHERE account_id=v_acc AND order_id=v_order AND voucher_document_id=v_candidate)
     OR (SELECT status FROM public.order_logistics WHERE order_id=v_order) <> 'ready_for_dispatch'
     OR (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order)
        IS DISTINCT FROM v_destination_candidate THEN
    RAISE EXCEPTION 'VRQ18 failed to reject stale claim or changed order';
  END IF;
  RAISE NOTICE 'PASS SHALOM-VRQ-18: outdated V2 claim rejected under the same logistics lock, current V3 and state preserved';



END $$;
ROLLBACK;
