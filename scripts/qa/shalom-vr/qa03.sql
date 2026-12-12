-- SHALOM VR-12 QA-03; synthetic data, rollback after each case.
BEGIN;
\ir fixture.sql
DO $$
DECLARE f record; q record; r jsonb; oldpay uuid; otherpay uuid; corrected uuid;
BEGIN
 SELECT * INTO f FROM pg_temp.vr_fixture('vr03','reviewed');
 UPDATE public.order_payment_settings SET activated_at='2020-01-01',balance_trusted_since='2000-01-01' WHERE account_id=f.acc;
 INSERT INTO public.order_financials(order_id,account_id) VALUES(f.ord,f.acc) ON CONFLICT DO NOTHING;
 r:=public.register_order_payment(f.acc,f.sup,f.ord,'vr03-a-'||f.ord,'4','advance','Yape',NULL,now(),f.doc,NULL);
 IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'setup register %',r; END IF;
 oldpay:=(r->>'payment_id')::uuid;
 r:=public.confirm_order_payment(f.acc,f.sup,oldpay,(r->>'row_version')::int);
 IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'setup confirm %',r; END IF;
 r:=public.activate_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,2,
  (SELECT version FROM public.order_logistics WHERE order_id=f.ord),
  (SELECT identifier_version FROM public.order_shipments WHERE order_id=f.ord));
 IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'setup activate %',r; END IF;

 r:=public.register_order_payment(f.acc,f.sup,f.ord,'vr03-b-'||f.ord,'1','other','Yape',NULL,now(),f.doc,NULL);
 IF r->>'reason' IS DISTINCT FROM 'invalid_evidence' THEN RAISE EXCEPTION 'F01 V1 reused %',r; END IF;
 RAISE NOTICE 'PASS VR03-F01: V1 cannot back a new payment';

 r:=public.register_order_payment(f.acc,f.sup,f.ord,'vr03-c-'||f.ord,'1','other','Yape',NULL,now(),f.cand,NULL);
 IF r->>'reason' IS DISTINCT FROM 'invalid_evidence' THEN RAISE EXCEPTION 'F02 V2 reused %',r; END IF;
 RAISE NOTICE 'PASS VR03-F02: V2 cannot back a new payment';

 r:=public.register_order_payment(f.acc,f.sup,f.ord,'vr03-d-'||f.ord,'1','other','Yape',NULL,now(),NULL,NULL);
 IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'setup second payment %',r; END IF;
 otherpay:=(r->>'payment_id')::uuid;
 r:=public.confirm_order_payment(f.acc,f.sup,otherpay,(r->>'row_version')::int);
 IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'setup second confirm %',r; END IF;
 r:=public.correct_order_payment(f.acc,f.sup,otherpay,(SELECT row_version FROM public.order_payments WHERE id=otherpay),
  'prevent another payment using old voucher','vr03-e-'||f.ord,'2','other','Yape',NULL,now(),f.doc,NULL);
 IF r->>'reason' IS DISTINCT FROM 'invalid_evidence' THEN RAISE EXCEPTION 'F04 cross-payment evidence %',r; END IF;
 IF (SELECT status FROM public.order_payments WHERE id=otherpay)<>'confirmed' THEN RAISE EXCEPTION 'F04 mutated payment'; END IF;
 RAISE NOTICE 'PASS VR03-F04: only original payment can retain its V1';

 r:=public.correct_order_payment(f.acc,f.sup,oldpay,(SELECT row_version FROM public.order_payments WHERE id=oldpay),
  'correct original amount with same historical proof','vr03-f-'||f.ord,'5','advance','Yape',NULL,now(),f.doc,NULL);
 IF r->>'ok' IS DISTINCT FROM 'true' OR r->>'changed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'F03 correction %',r; END IF;
 corrected:=(r->>'payment_id')::uuid;
 IF (SELECT evidence_document_id FROM public.order_payments WHERE id=corrected)<>f.doc OR
    (SELECT paid_confirmed FROM public.order_financials WHERE order_id=f.ord)<>6
 THEN RAISE EXCEPTION 'F03 audit and balance'; END IF;
 RAISE NOTICE 'PASS VR03-F03: historic payment corrected with V1 and balance intact';

 SELECT * INTO q FROM pg_temp.vr_fixture('vr03normal','plain');
 UPDATE public.order_payment_settings SET activated_at='2020-01-01',balance_trusted_since='2000-01-01' WHERE account_id=q.acc;
 INSERT INTO public.order_financials(order_id,account_id) VALUES(q.ord,q.acc) ON CONFLICT DO NOTHING;
 r:=public.register_order_payment(q.acc,q.sup,q.ord,'vr03-g-'||q.ord,'3','advance','Yape',NULL,now(),q.doc,NULL);
 IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'F05 normal voucher rejected %',r; END IF;
 RAISE NOTICE 'PASS VR03-F05: normal voucher still accepted';
 IF public.order_payments_check_evidence(q.acc,q.ord,f.doc)
  OR public.order_payments_check_evidence(f.acc,q.ord,f.doc)
 THEN RAISE EXCEPTION 'F06 other-account/order evidence'; END IF;
 RAISE NOTICE 'PASS VR03-F06: account/order isolation';
END $$;
ROLLBACK;
