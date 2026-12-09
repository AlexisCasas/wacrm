-- SHALOM-VR QA-02: recipient identity (VR-10) and Payments isolation (VR-11). Synthetic rows, everything rolled back.
BEGIN;
\ir fixture.sql
CREATE OR REPLACE FUNCTION pg_temp.act(f record, p_cand_version int) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.activate_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,p_cand_version,
    (SELECT version FROM public.order_logistics WHERE order_id=f.ord),(SELECT identifier_version FROM public.order_shipments WHERE order_id=f.ord));
END $$;
CREATE OR REPLACE FUNCTION pg_temp.auth_rcpt(f record, p_actor uuid, p_reason text, p_ack boolean) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.authorize_shalom_voucher_recipient(f.acc,p_actor,f.ord,f.cand,
    (SELECT row_version FROM public.order_voucher_replacement_candidates WHERE id=f.cand),(SELECT version FROM public.order_logistics WHERE order_id=f.ord),
    (SELECT identifier_version FROM public.order_shipments WHERE order_id=f.ord),p_reason,p_ack);
END $$;
DO $$
DECLARE f record; r jsonb; v_logi uuid := gen_random_uuid(); v text;
BEGIN
  SELECT * INTO f FROM pg_temp.vr_fixture('rcpt','reviewed');
  INSERT INTO auth.users(id,email) VALUES (v_logi,'vr-logi-'||v_logi||'@example.invalid');
  UPDATE public.profiles SET account_id=f.acc, account_role='agent' WHERE user_id=v_logi;
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_logi;

  FOREACH v IN ARRAY ARRAY['1234567','1234567A','1234567890123','',NULL] LOOP
    IF public.review_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,'11223344','DNI1','Lima',v,2)->>'reason' IS DISTINCT FROM 'invalid_identifiers'
      THEN RAISE EXCEPTION 'bad DNI accepted: %', v; END IF;
  END LOOP;
  BEGIN UPDATE public.order_voucher_replacement_candidates SET reviewed_dni='12AB' WHERE id=f.cand; RAISE EXCEPTION 'table accepted a bad DNI';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS VR10-SQL-1: malformed DNI refused by RPC and table';

  r := public.review_shalom_voucher_replacement(f.acc,v_logi,f.ord,f.cand,'11223344','DNI1','Lima','87654321',2);
  IF r->>'recipient_changed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'change not detected %', r; END IF;
  IF pg_temp.act(f,3)->>'reason' IS DISTINCT FROM 'recipient_change_requires_separate_approval' THEN RAISE EXCEPTION 'activated without authorization'; END IF;
  IF public.activate_shalom_voucher_replacement(f.acc,v_logi,f.ord,f.cand,3,(SELECT version FROM public.order_logistics WHERE order_id=f.ord),
       (SELECT identifier_version FROM public.order_shipments WHERE order_id=f.ord))->>'reason' IS DISTINCT FROM 'supervisor_required' THEN RAISE EXCEPTION 'logistics activated an identity change'; END IF;
  IF pg_temp.auth_rcpt(f,v_logi,'cliente pide que recoja un familiar',true)->>'reason' IS DISTINCT FROM 'supervisor_required' THEN RAISE EXCEPTION 'logistics authorized'; END IF;
  IF pg_temp.auth_rcpt(f,f.sup,'corto',true)->>'reason' IS DISTINCT FROM 'reason_and_customer_ack_required' THEN RAISE EXCEPTION 'short reason'; END IF;
  IF pg_temp.auth_rcpt(f,f.sup,'cliente pide que recoja un familiar',false)->>'reason' IS DISTINCT FROM 'reason_and_customer_ack_required' THEN RAISE EXCEPTION 'no attestation'; END IF;
  RAISE NOTICE 'PASS VR10-SQL-2: identity change blocked without Supervisor, reason and customer confirmation';

  IF pg_temp.auth_rcpt(f,f.sup,'cliente pide que recoja un familiar',true)->>'changed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'authorization refused'; END IF;
  r := public.review_shalom_voucher_replacement(f.acc,f.sup,f.ord,f.cand,'11223344','DNI1','Lima','87654322',3);
  IF pg_temp.act(f,4)->>'reason' IS DISTINCT FROM 'recipient_change_requires_separate_approval' THEN RAISE EXCEPTION 'old authorization reused'; END IF;
  RAISE NOTICE 'PASS VR10-SQL-3: a new review invalidates the previous authorization';

  PERFORM pg_temp.auth_rcpt(f,f.sup,'cliente pide que recoja un familiar',true);
  BEGIN UPDATE public.order_voucher_recipient_authorizations SET reason='otro motivo cualquiera' WHERE order_id=f.ord; RAISE EXCEPTION 'update accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM public.order_voucher_recipient_authorizations WHERE order_id=f.ord; RAISE EXCEPTION 'delete accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  r := pg_temp.act(f,4);
  IF r->>'recipient_changed' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'activation %', r; END IF;
  IF (SELECT reviewed_data->>'dni' FROM public.order_documents WHERE id=f.cand) <> '87654322'
     OR (SELECT reviewed_data->>'dni' FROM public.order_documents WHERE id=f.doc) <> '12345678'
     OR (SELECT dni FROM public.order_confirmations WHERE id=f.ord) <> '87654322'
     OR (SELECT changes->'dni'->>'new' FROM public.order_edits WHERE order_id=f.ord) <> '87654322'
     OR (SELECT count(*) FROM public.order_voucher_recipient_authorizations WHERE order_id=f.ord AND previous_dni='12345678') <> 2
     THEN RAISE EXCEPTION 'identity evidence wrong'; END IF;
  RAISE NOTICE 'PASS VR10-SQL-4: authorized change is audited, V1 keeps the old DNI, V2 and the order carry the new one';

  SELECT * INTO f FROM pg_temp.vr_fixture('same','reviewed');
  r := pg_temp.act(f,2);
  IF r->>'recipient_changed' IS DISTINCT FROM 'false' OR (SELECT count(*) FROM public.order_edits WHERE order_id=f.ord) <> 0
     OR (SELECT dni FROM public.order_confirmations WHERE id=f.ord) IS NOT NULL THEN RAISE EXCEPTION 'same identity changed the order %', r; END IF;
  RAISE NOTICE 'PASS VR10-SQL-5: the same identity needs no authorization and leaves the order untouched';

  SELECT * INTO f FROM pg_temp.vr_fixture('legacy','reviewed');
  UPDATE public.order_voucher_replacement_candidates SET reviewed_dni=NULL WHERE id=f.cand;
  IF pg_temp.act(f,2)->>'reason' IS DISTINCT FROM 'review_required' THEN RAISE EXCEPTION 'candidate without DNI activated'; END IF;
  RAISE NOTICE 'PASS VR10-SQL-6: a candidate reviewed without DNI cannot be activated';

END $$;

DO $$
DECLARE f record; r jsonb; v_pay uuid; v_new_pay uuid; v_other uuid;
BEGIN
  SELECT * INTO f FROM pg_temp.vr_fixture('pay','reviewed');
  UPDATE public.order_payment_settings SET activated_at='2020-01-01', balance_trusted_since='2000-01-01' WHERE account_id=f.acc;
  INSERT INTO public.order_financials(order_id,account_id) VALUES(f.ord,f.acc) ON CONFLICT DO NOTHING;
  r := public.register_order_payment(f.acc,f.sup,f.ord,'qa02-pay-'||f.ord,'4','advance','Yape',NULL,now(),f.doc,NULL);
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'legitimate voucher evidence refused %', r; END IF;
  v_pay := (r->>'payment_id')::uuid;
  r := public.confirm_order_payment(f.acc,f.sup,v_pay,(r->>'row_version')::int);
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'confirm %', r; END IF;
  IF pg_temp.act(f,2)->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'activation failed'; END IF;
  IF (SELECT evidence_document_id FROM public.order_payments WHERE id=v_pay) <> f.doc
     OR (SELECT paid_confirmed FROM public.order_financials WHERE order_id=f.ord) <> 4 THEN RAISE EXCEPTION 'history changed'; END IF;
  IF public.order_payments_check_evidence(f.acc,f.ord,f.doc) THEN RAISE EXCEPTION 'V1 incorrectly usable for a new payment'; END IF;
  IF public.order_payments_check_evidence(f.acc,f.ord,f.cand) THEN RAISE EXCEPTION 'VR replacement incorrectly usable for a new payment'; END IF;
  IF (SELECT request_key FROM public.order_documents WHERE id=f.cand) <> 'vr4-'||f.cand THEN RAISE EXCEPTION 'correction marker changed'; END IF;
  RAISE NOTICE 'PASS VR11-SQL-1: payment, amount, balance and V1 evidence unchanged by the correction';

  r := public.correct_order_payment(f.acc,f.sup,v_pay,(SELECT row_version FROM public.order_payments WHERE id=v_pay),'monto mal digitado','qa02-corr-'||f.ord,'5','advance','Yape',NULL,now(),f.doc,NULL);
  IF r->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'correction keeping V1 refused %', r; END IF;
  IF (SELECT paid_confirmed FROM public.order_financials WHERE order_id=f.ord) <> 5 THEN RAISE EXCEPTION 'balance wrong'; END IF;
  RAISE NOTICE 'PASS VR11-SQL-2: a payment citing the replaced V1 can still be corrected';

  -- a replaced voucher that no payment ever cited stays refused, as before
  SELECT * INTO f FROM pg_temp.vr_fixture('uncited','reviewed');
  PERFORM pg_temp.act(f,2);
  IF public.order_payments_check_evidence(f.acc,f.ord,f.doc) THEN RAISE EXCEPTION 'uncited superseded voucher accepted'; END IF;
  RAISE NOTICE 'PASS VR11-SQL-3: an uncited replaced voucher is not admitted';
END $$;
ROLLBACK;
