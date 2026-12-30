-- SHALOM-VR: Logistics replaces the voucher FILE of a processed voucher_direct order; the guide stays Supervisor-only.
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
     (v_owner,'vr-logi-owner@example.invalid'),
     (v_log,'vr-logi-logistics@example.invalid'),
     (v_sup,'vr-logi-supervisor@example.invalid');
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
    VALUES(v_contact,v_owner,v_acc,'51990000303','VR04 synthetic');
  INSERT INTO public.conversations(id,user_id,account_id,contact_id)
    VALUES(v_conv,v_owner,v_acc,v_contact);
  INSERT INTO public.order_confirmations
    (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
     seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES(v_order,v_acc,v_conv,'synthetic','900000027','product',1,10,'Lima','seller','seller','vr-logi','held');

  v_out:=public.register_order_document(v_acc,v_log,v_old_doc,v_order,NULL,'vr-logi-original',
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

  v_out:=public.stage_shalom_voucher_replacement(v_acc,v_log,v_order,v_candidate,'vr-logi-v2',
    'other',format('account-%s/orders/%s/vouchers/%s/replacement.pdf',v_acc,v_order,v_candidate),
    'replacement.pdf','application/pdf',1000,v_hash_new);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'logistics staging: %',v_out; END IF;

  -- a different guide is still refused for Logistics
  v_out:=public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_candidate,'12345799','XYZ799','Lima','44556677',1);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'logistics review: %',v_out; END IF;
  SELECT version INTO v_log_version FROM public.order_logistics WHERE order_id=v_order;
  v_out:=public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_candidate,2,v_log_version,1);
  IF (v_out->>'reason') IS DISTINCT FROM 'supervisor_required' THEN
    RAISE EXCEPTION 'logistics changed the guide: %',v_out;
  END IF;

  -- a packed (standard) processed order stays Supervisor-only. packaging_mode is immutable by trigger, so this is
  -- covered by the policy unit test and by the unchanged condition, not by mutating the fixture here.

  v_out:=public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_candidate,'12345700','XYZ700','Lima','44556677',2);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'logistics re-review: %',v_out; END IF;
  v_out:=public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_candidate,3,v_log_version,1);
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR (v_out->>'guide_changed') IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'logistics activation: %',v_out;
  END IF;

  IF (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_candidate
     OR (SELECT status FROM public.order_logistics WHERE order_id=v_order) <> 'ready_for_dispatch'
     OR (SELECT tracking_number||'/'||tracking_code||'/'||identifier_version
         FROM public.order_shipments WHERE order_id=v_order) IS DISTINCT FROM '12345700/XYZ700/1'
     OR (SELECT status FROM public.order_documents WHERE id=v_old_doc) <> 'superseded'
     OR (SELECT count(*) FROM public.order_customer_template_dispatches WHERE order_id=v_order) <> 1 THEN
    RAISE EXCEPTION 'logistics replacement invariant not preserved';
  END IF;
  -- the existing manual send must pick the NEW file; claiming sends nothing by itself
  UPDATE public.order_logistics_settings SET voucher_customer_template_name='synthetic_voucher',
    voucher_customer_template_language='es' WHERE account_id=v_acc;
  v_out:=public.begin_order_customer_template(v_acc,v_log,v_order,'voucher');
  IF (v_out->>'ok') IS DISTINCT FROM 'true' OR (v_out->>'voucher_document_id') IS DISTINCT FROM v_candidate::text THEN
    RAISE EXCEPTION 'manual send did not target the new voucher: %',v_out;
  END IF;
  RAISE NOTICE 'PASS SHALOM-VR LOGISTICS: file replaced, guide, status and notices unchanged; guide change refused';
END $$;
ROLLBACK;
