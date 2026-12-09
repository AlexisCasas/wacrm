-- SHALOM-VR-02 smoke/regression test. Disposable DB only; all writes rolled back.
BEGIN;
DO $$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_log uuid := gen_random_uuid();
  v_sup uuid := gen_random_uuid();
  v_comm uuid := gen_random_uuid();
  v_acc uuid;
  v_order uuid := gen_random_uuid();
  v_doc uuid := gen_random_uuid();
  v_cand uuid := gen_random_uuid();
  v_new uuid := gen_random_uuid();
  v_hash text := encode(sha256(convert_to('different corrected voucher', 'UTF8')), 'hex');
  v_old_hash text := encode(sha256(convert_to('original voucher', 'UTF8')), 'hex');
  v_r jsonb;
  v_count int;
  v_doc_status text;
  v_pointer uuid;
BEGIN
  INSERT INTO auth.users (id,email) VALUES
    (v_owner,'vr02-owner@example.invalid'),(v_log,'vr02-log@example.invalid'),
    (v_sup,'vr02-sup@example.invalid'),(v_comm,'vr02-comm@example.invalid');
  SELECT account_id INTO v_acc FROM public.profiles WHERE user_id = v_owner;
  IF v_acc IS NULL THEN RAISE EXCEPTION 'No synthetic account'; END IF;
  UPDATE public.profiles SET account_id = v_acc, account_role = 'agent'
    WHERE user_id IN (v_log,v_sup,v_comm);
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id = v_log;
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id = v_sup;
  UPDATE public.profiles SET operational_role = 'commercial' WHERE user_id = v_comm;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
    VALUES(v_acc,true,true,true)
    ON CONFLICT (account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true;
  INSERT INTO public.order_confirmations
    (id,account_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
  VALUES (v_order,v_acc,'synthetic','900000001','product',1,10,'Lima','seller','seller','vr02-test-order','held');

  v_r := public.register_order_document(
     v_acc,v_log,v_doc,v_order,NULL,'vr02-original',
     format('account-%s/orders/%s/vouchers/%s/old.pdf',v_acc,v_order,v_doc),
     'old.pdf','application/pdf',1000,v_old_hash,false);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture upload %', v_r; END IF;
  v_r := public.review_order_document(v_acc,v_log,v_doc,'validate',NULL,
    '{"shalom_number":"12345678","shalom_code":"ABC123"}'::jsonb);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture validate %', v_r; END IF;

  -- OFF means no staging whatsoever.
  v_r := public.stage_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,'vr02-1','not_found',
     format('account-%s/orders/%s/vouchers/%s/new.pdf',v_acc,v_order,v_cand),
     'new.pdf','application/pdf',1000,v_hash);
  IF (v_r->>'reason') IS DISTINCT FROM 'feature_disabled' THEN RAISE EXCEPTION 'default OFF failed: %',v_r; END IF;

  INSERT INTO public.order_logistics_settings(account_id,shalom_voucher_replacement_enabled)
     VALUES(v_acc,true) ON CONFLICT(account_id) DO UPDATE SET shalom_voucher_replacement_enabled=true;

  -- Commercial is not allowed, including a synthetic actor of the same account.
  BEGIN
    PERFORM public.stage_shalom_voucher_replacement(v_acc,v_comm,v_order,v_cand,'vr02-1','not_found',
       format('account-%s/orders/%s/vouchers/%s/new.pdf',v_acc,v_order,v_cand),
       'new.pdf','application/pdf',1000,v_hash);
    RAISE EXCEPTION 'Commercial was permitted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  v_r := public.stage_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,'vr02-1','not_found',
     format('account-%s/orders/%s/vouchers/%s/new.pdf',v_acc,v_order,v_cand),
     'new.pdf','application/pdf',1000,v_hash);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' OR (v_r->>'created') IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'expected staging success: %',v_r;
  END IF;

  SELECT count(*) INTO v_count FROM public.order_voucher_replacement_candidates WHERE order_id=v_order;
  IF v_count <> 1 THEN RAISE EXCEPTION 'candidate count: %',v_count; END IF;
  v_r := public.stage_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,'vr02-1','not_found',
     format('account-%s/orders/%s/vouchers/%s/new.pdf',v_acc,v_order,v_new),
     'new.pdf','application/pdf',1000,v_hash);
  IF (v_r->>'created') IS DISTINCT FROM 'false' OR (v_r->>'candidate_id') IS DISTINCT FROM v_cand::text THEN
    RAISE EXCEPTION 'idempotency failed: %',v_r;
  END IF;
  v_r := public.stage_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,'vr02-2','wrong_destination',
     format('account-%s/orders/%s/vouchers/%s/new.pdf',v_acc,v_order,v_new),
     'new.pdf','application/pdf',1000,v_hash);
  IF (v_r->>'reason') IS DISTINCT FROM 'pending_exists' THEN RAISE EXCEPTION 'missing single pending gate: %',v_r; END IF;

  -- VR-03 review is a no-op on the current voucher, tracking and messages.
  BEGIN
    PERFORM public.review_shalom_voucher_replacement(v_acc,v_comm,v_order,v_cand,
      '12345679','ABC124','Huancayo','44556677',1);
    RAISE EXCEPTION 'Commercial reviewed a Shalom candidate';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  v_r := public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,
    '12345679','ABC124','Huancayo','44556677',1);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' OR (v_r->>'changed') IS DISTINCT FROM 'true'
     OR (v_r->>'destination_changed') IS DISTINCT FROM 'true' OR (v_r->>'row_version') IS DISTINCT FROM '2' THEN
    RAISE EXCEPTION 'VR03 review failed: %',v_r;
  END IF;
  v_r := public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,
    '12345679','ABC124','Huancayo','44556677',2);
  IF (v_r->>'changed') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'VR03 review idempotency: %',v_r; END IF;
  v_r := public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,
    '12345679','ABC124','Huancayo','44556677',1);
  IF (v_r->>'reason') IS DISTINCT FROM 'stale' THEN RAISE EXCEPTION 'VR03 stale review accepted: %',v_r; END IF;
  v_r := public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,
    'invalid','ABC124','Huancayo','44556677',2);
  IF (v_r->>'reason') IS DISTINCT FROM 'invalid_identifiers' THEN RAISE EXCEPTION 'VR03 invalid identifiers: %',v_r; END IF;
  SELECT count(*) INTO v_count FROM public.order_voucher_replacement_events
    WHERE account_id=v_acc AND order_id=v_order AND candidate_id=v_cand AND event_type='reviewed';
  IF v_count<>1 THEN RAISE EXCEPTION 'VR03 review audit count %',v_count; END IF;
  v_r := public.withdraw_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,1);
  IF (v_r->>'reason') IS DISTINCT FROM 'stale' THEN RAISE EXCEPTION 'VR03 stale withdrawal accepted: %',v_r; END IF;
  v_r := public.withdraw_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,2);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' OR (v_r->>'changed') IS DISTINCT FROM 'true'
     OR (v_r->>'row_version') IS DISTINCT FROM '3' THEN RAISE EXCEPTION 'VR03 withdrawal failed: %',v_r; END IF;
  v_r := public.withdraw_shalom_voucher_replacement(v_acc,v_log,v_order,v_cand,2);
  IF (v_r->>'changed') IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'VR03 withdrawal replay failed: %',v_r; END IF;
  SELECT count(*) INTO v_count FROM public.order_voucher_replacement_events
    WHERE account_id=v_acc AND order_id=v_order AND candidate_id=v_cand;
  IF v_count<>2 THEN RAISE EXCEPTION 'VR03 expected 2 audit events, found %',v_count; END IF;
  v_r := public.stage_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,'vr02-2','wrong_destination',
    format('account-%s/orders/%s/vouchers/%s/new.pdf',v_acc,v_order,v_new),
    'new.pdf','application/pdf',1000,v_hash);
  IF (v_r->>'created') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'VR03 restaging refused: %',v_r; END IF;
  RAISE NOTICE 'PASS SHALOM-VR-03: review, version guard, audit, withdrawal, restaging, original untouched';

  SELECT status INTO v_doc_status FROM public.order_documents WHERE id=v_doc;
  SELECT voucher_document_id INTO v_pointer FROM public.order_logistics WHERE order_id=v_order;
  IF v_doc_status <> 'validated' OR v_pointer IS DISTINCT FROM v_doc THEN
    RAISE EXCEPTION 'original voucher changed % %',v_doc_status,v_pointer;
  END IF;
  SELECT count(*) INTO v_count FROM public.order_shipments WHERE order_id=v_order;
  IF v_count <> 0 THEN RAISE EXCEPTION 'shipment was created'; END IF;
  RAISE NOTICE 'PASS SHALOM-VR-02: flag, authorization, staging, idempotency, original voucher preserved';

  -- VR-04. Enable ONLY the synthetic account in this rollback-only transaction.
  INSERT INTO public.order_shipment_settings(account_id,shalom_tracking_enabled)
    VALUES(v_acc,true) ON CONFLICT(account_id) DO UPDATE SET shalom_tracking_enabled=true;
  SELECT version INTO v_count FROM public.order_logistics WHERE order_id=v_order;
  v_r := public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,1,v_count,NULL);
  IF (v_r->>'reason') IS DISTINCT FROM 'review_required' THEN
    RAISE EXCEPTION 'VR04 unreviewed candidate accepted: %',v_r;
  END IF;
  v_r := public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,'12345679','ABC124','Huancayo','44556677',1);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'VR04 review fixture: %',v_r; END IF;
  v_r := public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,2,v_count,NULL);
  IF (v_r->>'reason') IS DISTINCT FROM 'destination_change_requires_separate_approval' THEN
    RAISE EXCEPTION 'VR04 changed destination allowed: %',v_r;
  END IF;
  v_r := public.review_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,'12345679','ABC124','Lima','44556677',2);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'VR04 corrected destination fixture: %',v_r; END IF;
  v_r := public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,3,v_count+1,NULL);
  IF (v_r->>'reason') IS DISTINCT FROM 'stale' THEN RAISE EXCEPTION 'VR04 stale logistics accepted: %',v_r; END IF;
  BEGIN
    PERFORM public.activate_shalom_voucher_replacement(v_acc,v_comm,v_order,v_new,3,v_count,NULL);
    RAISE EXCEPTION 'VR04 commercial activated correction';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  v_r := public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,3,v_count,NULL);
  IF (v_r->>'ok') IS DISTINCT FROM 'true' OR (v_r->>'changed') IS DISTINCT FROM 'true'
    OR (v_r->>'activated') IS DISTINCT FROM 'true'
    OR (v_r->>'document_id') IS DISTINCT FROM v_new::text THEN
    RAISE EXCEPTION 'VR04 activation refused: %',v_r;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.id=v_doc AND d.status='superseded')
    OR NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.id=v_new AND d.status='validated' AND d.version=2)
    OR (SELECT voucher_document_id FROM public.order_logistics WHERE order_id=v_order) IS DISTINCT FROM v_new
    OR (SELECT status FROM public.order_logistics WHERE order_id=v_order) <> 'voucher_validated'
    OR (SELECT status FROM public.order_voucher_replacement_candidates WHERE id=v_new) <> 'approved' THEN
    RAISE EXCEPTION 'VR04 document/version/logistics invariant failed';
  END IF;
  SELECT count(*) INTO v_count FROM public.order_documents
     WHERE account_id=v_acc AND order_id=v_order AND kind='voucher' AND status='validated';
  IF v_count<>1 THEN RAISE EXCEPTION 'VR04 multiple validated vouchers %',v_count; END IF;
  SELECT count(*) INTO v_count FROM public.order_voucher_replacement_activations
     WHERE account_id=v_acc AND order_id=v_order AND candidate_id=v_new
       AND previous_document_id=v_doc AND new_document_id=v_new;
  IF v_count<>1 THEN RAISE EXCEPTION 'VR04 activation audit missing'; END IF;
  SELECT count(*) INTO v_count FROM public.order_customer_template_dispatches
    WHERE order_id=v_order;
  IF v_count<>0 THEN RAISE EXCEPTION 'VR04 fabricated customer message'; END IF;
  SELECT count(*) INTO v_count FROM public.order_shipments WHERE order_id=v_order;
  IF v_count<>0 THEN RAISE EXCEPTION 'VR04 unexpectedly created a pre-dispatch shipment'; END IF;
  v_r := public.activate_shalom_voucher_replacement(v_acc,v_log,v_order,v_new,3,1,NULL);
  IF (v_r->>'changed') IS DISTINCT FROM 'false' OR (v_r->>'activated') IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'VR04 replay changed state: %',v_r;
  END IF;
  IF has_function_privilege('authenticated',
     'public.activate_shalom_voucher_replacement(uuid,uuid,uuid,uuid,integer,integer,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'VR04 authenticated can directly activate';
  END IF;
  RAISE NOTICE 'PASS SHALOM-VR-04: no activation before review, destination guard, roles, atomic promotion, history, replay, no Meta send';

END $$;
ROLLBACK;
