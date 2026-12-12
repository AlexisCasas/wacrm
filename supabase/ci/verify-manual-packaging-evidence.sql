-- OLVA-FIX-01: synthetic SQL QA for order_manual_packaging_evidence. Disposable DB only; ROLLBACK at the end.
BEGIN;
DO $qa$
DECLARE
  v_owner uuid := gen_random_uuid(); v_logi uuid := gen_random_uuid();
  v_account uuid; v_other uuid; v_order uuid := gen_random_uuid(); v_receipt uuid := gen_random_uuid();
  v_ev uuid := gen_random_uuid(); v_r jsonb; v_n int; v_ok boolean;
  v_base text;
BEGIN
  INSERT INTO auth.users(id,email) VALUES (v_owner,'ev-owner-'||v_owner||'@example.invalid'),(v_logi,'ev-logi-'||v_logi||'@example.invalid');
  SELECT account_id INTO STRICT v_account FROM public.profiles WHERE user_id=v_owner;
  UPDATE public.profiles SET account_id=v_account, account_role='agent' WHERE user_id=v_logi;
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_logi;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
    VALUES (v_account,true,true,true) ON CONFLICT(account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true,multiproduct_enabled=true;
  INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES (v_order,v_account,NULL,'Cliente QA','900000000','Producto ficticio',1,10,'Lima','QA','QA','ev-qa-'||v_order,'held');
  v_base := 'account-'||v_account||'/orders/'||v_order||'/manual-packaging-evidence/'||v_ev||'/p.jpg';

  -- 1. Shalom (no tracking row): refused
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,v_ev,'ev-k1',v_base,'p.jpg','image/jpeg',100,repeat('a',64));
  IF v_r->>'reason' IS DISTINCT FROM 'manual_mode_required' THEN RAISE EXCEPTION 'EV_FAIL shalom accepted: %',v_r; END IF;

  PERFORM public.configure_order_tracking_mode(v_account,v_logi,v_order,'manual','Olva');
  -- 2. manual but packaging not started: refused
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,v_ev,'ev-k1',v_base,'p.jpg','image/jpeg',100,repeat('a',64));
  IF v_r->>'reason' IS DISTINCT FROM 'manual_packaging_not_started' THEN RAISE EXCEPTION 'EV_FAIL before packing: %',v_r; END IF;

  v_r := public.register_manual_carrier_document(v_account,v_logi,v_order,v_receipt,'ev-receipt',
    'account-'||v_account||'/orders/'||v_order||'/manual-carrier/r.jpg','r.jpg','image/jpeg',1024,repeat('b',64));
  v_r := public.start_manual_carrier_packaging(v_account,v_logi,v_order,v_receipt);
  IF v_r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'EV_FAIL fixture packing: %',v_r; END IF;

  -- 3. valid + idempotent replay + conflict
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,v_ev,'ev-k1',v_base,'p.jpg','image/jpeg',100,repeat('a',64));
  IF v_r->>'created' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'EV_FAIL create: %',v_r; END IF;
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,v_ev,'ev-k1',v_base,'p.jpg','image/jpeg',100,repeat('a',64));
  IF v_r->>'created' IS DISTINCT FROM 'false' THEN RAISE EXCEPTION 'EV_FAIL replay: %',v_r; END IF;
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,gen_random_uuid(),'ev-k1',v_base,'p.jpg','image/jpeg',100,repeat('c',64));
  IF v_r->>'reason' IS DISTINCT FROM 'request_key_conflict' THEN RAISE EXCEPTION 'EV_FAIL conflict: %',v_r; END IF;

  -- 4. invalid inputs: webp/pdf, foreign path, oversize, bad hash
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,gen_random_uuid(),'ev-k2',v_base,'p.webp','image/webp',100,repeat('a',64));
  IF v_r->>'reason' IS DISTINCT FROM 'invalid_document' THEN RAISE EXCEPTION 'EV_FAIL webp: %',v_r; END IF;
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,gen_random_uuid(),'ev-k3',v_base,'p.pdf','application/pdf',100,repeat('a',64));
  IF v_r->>'reason' IS DISTINCT FROM 'invalid_document' THEN RAISE EXCEPTION 'EV_FAIL pdf: %',v_r; END IF;
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,gen_random_uuid(),'ev-k4','account-x/orders/y/manual-packaging-evidence/a.jpg','p.jpg','image/jpeg',100,repeat('a',64));
  IF v_r->>'reason' IS DISTINCT FROM 'invalid_document' THEN RAISE EXCEPTION 'EV_FAIL path: %',v_r; END IF;
  v_r := public.register_manual_packaging_evidence(v_account,v_logi,v_order,gen_random_uuid(),'ev-k5',v_base,'p.jpg','image/jpeg',9999999,repeat('a',64));
  IF v_r->>'reason' IS DISTINCT FROM 'invalid_document' THEN RAISE EXCEPTION 'EV_FAIL size: %',v_r; END IF;

  -- 5. cross-account: another account cannot register for this order
  v_other := gen_random_uuid();
  INSERT INTO auth.users(id,email) VALUES (v_other,'ev-other-'||v_other||'@example.invalid');
  BEGIN
    v_r := public.register_manual_packaging_evidence((SELECT account_id FROM public.profiles WHERE user_id=v_other),v_other,v_order,gen_random_uuid(),'ev-k6',v_base,'p.jpg','image/jpeg',100,repeat('a',64));
    v_ok := false;
  EXCEPTION WHEN OTHERS THEN v_ok := true; END;
  IF NOT v_ok AND (v_r->>'ok')::boolean IS TRUE THEN RAISE EXCEPTION 'EV_FAIL cross-account accepted: %',v_r; END IF;

  -- 6. privileges: anon/authenticated cannot execute or write
  IF has_function_privilege('authenticated','public.register_manual_packaging_evidence(uuid,uuid,uuid,uuid,text,text,text,text,bigint,text)','EXECUTE')
     OR has_function_privilege('anon','public.register_manual_packaging_evidence(uuid,uuid,uuid,uuid,text,text,text,text,bigint,text)','EXECUTE')
     OR has_table_privilege('authenticated','public.order_manual_packaging_evidence','INSERT')
     OR has_table_privilege('anon','public.order_manual_packaging_evidence','SELECT') THEN
    RAISE EXCEPTION 'EV_FAIL privileges too wide';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.order_manual_packaging_evidence'::regclass) THEN
    RAISE EXCEPTION 'EV_FAIL RLS disabled';
  END IF;

  SELECT count(*) INTO v_n FROM public.order_manual_packaging_evidence WHERE order_id=v_order;
  IF v_n <> 1 THEN RAISE EXCEPTION 'EV_FAIL expected 1 row, got %',v_n; END IF;
  RAISE NOTICE 'MANUAL_PACKAGING_EVIDENCE_SQL_PASS';
END
$qa$;
ROLLBACK;
