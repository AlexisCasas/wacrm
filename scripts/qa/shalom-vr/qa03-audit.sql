-- SHALOM-VR QA-03: what qa03.sql does not cover (V3 chain, replays, recorded payments, audit, permissions, same-account isolation). Rolled back.
BEGIN;
\ir fixture.sql
DO $$
DECLARE f record; r jsonb; pay uuid; rec uuid; corr uuid; corr2 uuid; v3 uuid := gen_random_uuid(); v_logi uuid := gen_random_uuid();
  ord2 uuid := gen_random_uuid(); doc2 uuid := gen_random_uuid(); n int; v_state text;
BEGIN
  SELECT * INTO f FROM pg_temp.vr_fixture('vr03audit','reviewed');
  UPDATE public.order_payment_settings SET activated_at='2020-01-01',balance_trusted_since='2000-01-01' WHERE account_id=f.acc;
  INSERT INTO public.order_financials(order_id,account_id) VALUES(f.ord,f.acc) ON CONFLICT DO NOTHING;
  INSERT INTO auth.users(id,email) VALUES (v_logi,'vr03-logi-'||v_logi||'@example.invalid');
  UPDATE public.profiles SET account_id=f.acc, account_role='agent' WHERE user_id=v_logi;
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_logi;

  -- a RECORDED (not yet confirmed) payment that cites V1 before the replacement
  r := public.register_order_payment(f.acc,f.sup,f.ord,'a-'||f.ord,'4','advance','Yape','OP-A-'||f.ord,now(),f.doc,NULL);
  pay := (r->>'payment_id')::uuid;
  IF public.activate_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,2,(SELECT version FROM public.order_logistics WHERE order_id=f.ord),
       (SELECT identifier_version FROM public.order_shipments WHERE order_id=f.ord))->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'activate v2'; END IF;
  r := public.register_order_payment(f.acc,f.sup,f.ord,'a-'||f.ord,'4','advance','Yape','OP-A-'||f.ord,now(),f.doc,NULL);
  IF r->>'created' IS DISTINCT FROM 'false' OR (r->>'payment_id')::uuid <> pay THEN RAISE EXCEPTION 'register replay %', r; END IF;
  IF public.confirm_order_payment(f.acc,f.sup,pay,1)->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'recorded payment not confirmable'; END IF;
  IF (SELECT count(*) FROM public.order_payments WHERE order_id=f.ord) <> 1
     OR (SELECT paid_confirmed FROM public.order_financials WHERE order_id=f.ord) <> 4 THEN RAISE EXCEPTION 'replay duplicated money'; END IF;
  RAISE NOTICE 'PASS VR03-F03: replay of the original registration and confirmation of a pre-replacement payment keep amounts';

  -- V3 on top of V2
  r := public.stage_shalom_voucher_replacement(f.acc,f.sup,f.ord,v3,'s-'||v3,'not_found',
       format('account-%s/orders/%s/vouchers/%s/v3.pdf',f.acc,f.ord,v3),'v3.pdf','application/pdf',1000,encode(sha256(convert_to(v3::text,'UTF8')),'hex'));
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'stage v3 %', r; END IF;
  r := public.review_shalom_voucher_replacement(f.acc,f.sup,f.ord,v3,'90909090','VR3X','Lima','12345678',1);
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'review v3 %', r; END IF;
  r := public.activate_shalom_voucher_replacement(f.acc,f.sup,f.ord,v3,2,(SELECT version FROM public.order_logistics WHERE order_id=f.ord),
       (SELECT identifier_version FROM public.order_shipments WHERE order_id=f.ord));
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'activate v3 %', r; END IF;
  IF public.register_order_payment(f.acc,f.sup,f.ord,'b-'||f.ord,'1','other','Yape',NULL,now(),f.doc,NULL)->>'reason' IS DISTINCT FROM 'invalid_evidence'
     THEN RAISE EXCEPTION 'V1 reused after V3'; END IF;
  RAISE NOTICE 'PASS VR03-F01: V1 still refused for a new payment after V3';
  IF public.register_order_payment(f.acc,f.sup,f.ord,'c-'||f.ord,'1','other','Yape',NULL,now(),f.cand,NULL)->>'reason' IS DISTINCT FROM 'invalid_evidence'
     OR public.register_order_payment(f.acc,f.sup,f.ord,'d-'||f.ord,'1','other','Yape',NULL,now(),v3,NULL)->>'reason' IS DISTINCT FROM 'invalid_evidence'
     THEN RAISE EXCEPTION 'V2 or V3 accepted'; END IF;
  RAISE NOTICE 'PASS VR03-F02: V2 and V3 refused for new payments';

  -- only the Supervisor corrects; the exception does not widen that
  BEGIN
    PERFORM public.correct_order_payment(f.acc,v_logi,pay,2,'intento de logistica','e-'||f.ord,'5','advance','Yape',NULL,now(),f.doc,NULL);
    RAISE EXCEPTION 'logistics corrected a payment';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  r := public.correct_order_payment(f.acc,f.sup,pay,2,'monto mal digitado','f-'||f.ord,'5','advance','Yape','OP-A-'||f.ord,now(),f.doc,NULL);
  corr := (r->>'payment_id')::uuid;
  r := public.correct_order_payment(f.acc,f.sup,pay,2,'monto mal digitado','f-'||f.ord,'5','advance','Yape','OP-A-'||f.ord,now(),f.doc,NULL);
  IF r->>'changed' IS DISTINCT FROM 'false' OR (r->>'payment_id')::uuid <> corr THEN RAISE EXCEPTION 'correction replay %', r; END IF;
  IF public.correct_order_payment(f.acc,f.sup,pay,NULL,'segunda correccion del anulado','g-'||f.ord,'6','advance','Yape',NULL,now(),f.doc,NULL)->>'reason'
     IS DISTINCT FROM 'not_correctable' THEN RAISE EXCEPTION 'voided payment corrected again'; END IF;
  r := public.correct_order_payment(f.acc,f.sup,corr,(SELECT row_version FROM public.order_payments WHERE id=corr),'segundo ajuste','h-'||f.ord,'6','advance','Yape',NULL,now(),f.doc,NULL);
  corr2 := (r->>'payment_id')::uuid;
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'successor cannot keep V1 %', r; END IF;
  IF (SELECT count(*) FROM public.order_payments WHERE evidence_document_id=f.doc AND status IN ('recorded','confirmed')) <> 1
     OR (SELECT paid_confirmed FROM public.order_financials WHERE order_id=f.ord) <> 6 THEN RAISE EXCEPTION 'live evidence or balance wrong'; END IF;
  RAISE NOTICE 'PASS VR03-F03: correction is Supervisor-only, idempotent, repeatable by its successor, one live payment on V1';

  IF (SELECT string_agg(event_type, ',' ORDER BY event_type) FROM public.order_payment_events WHERE payment_id=corr2 AND evidence_document_id=f.doc)
       <> 'payment_confirmed,payment_corrected,payment_registered'
     OR NOT EXISTS (SELECT 1 FROM public.order_payment_events WHERE payment_id=corr AND event_type='payment_voided' AND evidence_document_id=f.doc)
     THEN RAISE EXCEPTION 'audit trail incomplete'; END IF;
  RAISE NOTICE 'PASS VR03-F03: audit trail keeps V1 on void, registration, confirmation and correction';

  -- voiding releases the live-evidence index, but a NEW payment still cannot take V1
  IF public.void_order_payment(f.acc,f.sup,corr2,(SELECT row_version FROM public.order_payments WHERE id=corr2),'anulado en prueba')->>'ok' IS DISTINCT FROM 'true'
     THEN RAISE EXCEPTION 'void'; END IF;
  IF public.register_order_payment(f.acc,f.sup,f.ord,'i-'||f.ord,'1','other','Yape',NULL,now(),f.doc,NULL)->>'reason' IS DISTINCT FROM 'invalid_evidence'
     THEN RAISE EXCEPTION 'voided evidence reused'; END IF;
  RAISE NOTICE 'PASS VR03-F04: after voiding, V1 cannot be taken by another payment';

  -- no live payment cites V1 now, so only the rule can refuse it: a payment WITHOUT evidence must not adopt it
  r := public.register_order_payment(f.acc,f.sup,f.ord,'q-'||f.ord,'1','other','Yape',NULL,now(),NULL,NULL);
  rec := (r->>'payment_id')::uuid;
  PERFORM public.confirm_order_payment(f.acc,f.sup,rec,1);
  FOREACH v_state IN ARRAY ARRAY[f.doc::text, f.cand::text, v3::text, gen_random_uuid()::text] LOOP
    r := public.correct_order_payment(f.acc,f.sup,rec,2,'adoptar comprobante ajeno','r-'||v_state,'1','other','Yape',NULL,now(),v_state::uuid,NULL);
    IF r->>'reason' IS DISTINCT FROM 'invalid_evidence' THEN RAISE EXCEPTION 'payment without evidence adopted % : %', v_state, r; END IF;
  END LOOP;
  IF (SELECT status FROM public.order_payments WHERE id=rec) <> 'confirmed' THEN RAISE EXCEPTION 'refusal mutated the payment'; END IF;
  RAISE NOTICE 'PASS VR03-F04: a payment without evidence cannot adopt V1, V2, V3 or an unknown document';

  -- another order of the SAME account
  INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES(ord2,f.acc,f.conv,'synthetic2','900000002','product',1,10,'Lima','seller','seller','vr-'||ord2,'held');
  INSERT INTO public.order_financials(order_id,account_id) VALUES(ord2,f.acc) ON CONFLICT DO NOTHING;
  r := public.register_order_payment(f.acc,f.sup,ord2,'j-'||ord2,'2','advance','Yape',NULL,now(),NULL,NULL);
  rec := (r->>'payment_id')::uuid;
  PERFORM public.confirm_order_payment(f.acc,f.sup,rec,1);
  IF public.register_order_payment(f.acc,f.sup,ord2,'k-'||ord2,'1','other','Yape',NULL,now(),f.doc,NULL)->>'reason' IS DISTINCT FROM 'invalid_evidence'
     OR public.correct_order_payment(f.acc,f.sup,rec,2,'evidencia de otro pedido','l-'||ord2,'2','advance','Yape',NULL,now(),f.doc,NULL)->>'reason' IS DISTINCT FROM 'invalid_evidence'
     THEN RAISE EXCEPTION 'cross-order evidence accepted'; END IF;
  RAISE NOTICE 'PASS VR03-F06: another order of the same account cannot use V1';

  -- the general duplicate rule is intact for an ordinary voucher
  SELECT * INTO f FROM pg_temp.vr_fixture('vr03dup','plain');
  UPDATE public.order_payment_settings SET activated_at='2020-01-01',balance_trusted_since='2000-01-01' WHERE account_id=f.acc;
  INSERT INTO public.order_financials(order_id,account_id) VALUES(f.ord,f.acc) ON CONFLICT DO NOTHING;
  PERFORM public.register_order_payment(f.acc,f.sup,f.ord,'m-'||f.ord,'1','advance','Yape',NULL,now(),f.doc,NULL);
  IF public.register_order_payment(f.acc,f.sup,f.ord,'n-'||f.ord,'1','other','Yape',NULL,now(),f.doc,NULL)->>'reason' IS DISTINCT FROM 'duplicate_evidence'
     THEN RAISE EXCEPTION 'duplicate evidence rule changed'; END IF;
  RAISE NOTICE 'PASS VR03-F05: an ordinary voucher works once and the duplicate rule is unchanged';

  -- an order that never had a replacement: its payments are corrected exactly as before (000009 broke this)
  rec := (SELECT id FROM public.order_payments WHERE order_id=f.ord AND status='recorded');
  PERFORM public.confirm_order_payment(f.acc,f.sup,rec,1);
  r := public.correct_order_payment(f.acc,f.sup,rec,2,'correccion sin reemplazo','o-'||f.ord,'2','advance','Yape',NULL,now(),f.doc,NULL);
  IF r->>'changed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'ordinary correction %', r; END IF;
  r := public.correct_order_payment(f.acc,f.sup,(r->>'payment_id')::uuid,NULL,'sin comprobante','p-'||f.ord,'3','advance','Yape',NULL,now(),NULL,NULL);
  IF r->>'changed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'ordinary correction without evidence %', r; END IF;
  RAISE NOTICE 'PASS VR03-F05: payments of an order without replacement are corrected as before';

  -- owners, SECURITY DEFINER, search_path and grants of the three payment functions involved
  FOR v_state IN SELECT unnest(ARRAY['order_payments_check_evidence','register_order_payment','correct_order_payment']) LOOP
    SELECT count(*) INTO n FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.proname=v_state
      AND p.prosecdef AND pg_get_userbyid(p.proowner)='postgres' AND p.proconfig = ARRAY['search_path=public']
      AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE')
      AND has_function_privilege('service_role',p.oid,'EXECUTE') = (v_state <> 'order_payments_check_evidence')
      AND NOT EXISTS (SELECT 1 FROM aclexplode(p.proacl) x WHERE x.grantee=0);
    IF n <> 1 OR (SELECT count(*) FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.proname=v_state) <> 1
      THEN RAISE EXCEPTION 'permissions or signature of % changed', v_state; END IF;
  END LOOP;
  RAISE NOTICE 'PASS VR03-F06: owner, SECURITY DEFINER, search_path and grants unchanged';
END $$;
ROLLBACK;
