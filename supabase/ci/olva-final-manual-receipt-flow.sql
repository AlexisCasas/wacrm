-- OLVA final flow: mode -> transport receipt sent -> processed -> finalized.
-- Disposable synthetic PostgreSQL fixture only. No Meta, WhatsApp, storage, or production.
BEGIN;
DO $qa$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_logi uuid := gen_random_uuid();
  v_super uuid := gen_random_uuid();
  v_account uuid;
  v_order uuid := gen_random_uuid();
  v_doc uuid := gen_random_uuid();
  v_dispatch uuid;
  v_result jsonb;
  v_stage text := 'init';
BEGIN
  INSERT INTO auth.users(id,email) VALUES
    (v_owner,'olva-final-owner-'||v_owner::text||'@example.invalid'),
    (v_logi,'olva-final-logi-'||v_logi::text||'@example.invalid'),
    (v_super,'olva-final-super-'||v_super::text||'@example.invalid');
  SELECT account_id INTO STRICT v_account FROM public.profiles WHERE user_id=v_owner;
  UPDATE public.profiles SET account_id=v_account, account_role='agent'
    WHERE user_id=v_logi;
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_logi;
  UPDATE public.profiles SET account_id=v_account, account_role='agent'
    WHERE user_id=v_super;
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id=v_super;
  INSERT INTO public.order_integration_settings
    (account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
  VALUES(v_account,true,true,true)
  ON CONFLICT(account_id) DO UPDATE SET
    confirm_enabled=true,logistics_mvp_enabled=true,multiproduct_enabled=true;
  INSERT INTO public.order_confirmations
    (id,account_id,conversation_id,customer_name,phone,product,quantity,price,
     destination,seller_name,confirmed_by_name,request_key,delivery_status)
  VALUES(v_order,v_account,NULL,'Olva synthetic','900000000','Producto QA',1,10,
    'Lima','QA','QA','olva-final-'||v_order::text,'held');

  v_stage := 'no manual workflow for Shalom default';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'process',NULL);
  IF v_result->>'reason' IS DISTINCT FROM 'manual_mode_required' THEN
    RAISE EXCEPTION 'Shalom default must reject manual process: %',v_result;
  END IF;

  v_stage := 'select manual agency';
  v_result := public.configure_order_tracking_mode(v_account,v_logi,v_order,'manual','Olva');
  IF v_result->>'ok' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Manual agency selection failed: %',v_result;
  END IF;

  v_stage := 'reject processing before sending a receipt';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'process',NULL);
  IF v_result->>'reason' IS DISTINCT FROM 'transport_receipt_send_required' THEN
    RAISE EXCEPTION 'Processing before sending receipt was allowed: %',v_result;
  END IF;

  v_stage := 'register transport receipt';
  v_result := public.register_manual_carrier_document(
    v_account,v_logi,v_order,v_doc,'olva-final-receipt',
    'account-'||v_account::text||'/orders/'||v_order::text||'/manual-carrier/qa.jpg',
    'olva.jpg','image/jpeg',1024,repeat('a',64));
  IF v_result->>'ok' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Synthetic receipt registration failed: %',v_result;
  END IF;

  v_stage := 'claim is not proof of sending';
  v_result := public.claim_manual_carrier_receipt_send(v_account,v_logi,v_order,v_doc,'olva-final-dispatch');
  IF v_result->>'ok' IS DISTINCT FROM 'true' OR v_result->>'dispatch_id' IS NULL THEN
    RAISE EXCEPTION 'Receipt dispatch claim failed: %',v_result;
  END IF;
  v_dispatch := (v_result->>'dispatch_id')::uuid;
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'process',NULL);
  IF v_result->>'reason' IS DISTINCT FROM 'transport_receipt_send_required' THEN
    RAISE EXCEPTION 'Claim incorrectly counted as sent: %',v_result;
  END IF;

  v_stage := 'sending is not proof of sending';
  v_result := public.mark_manual_carrier_receipt_sending(v_account,v_logi,v_dispatch);
  IF v_result->>'ok' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Mark sending failed: %',v_result;
  END IF;
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'process',NULL);
  IF v_result->>'reason' IS DISTINCT FROM 'transport_receipt_send_required' THEN
    RAISE EXCEPTION 'Sending incorrectly counted as sent: %',v_result;
  END IF;

  v_stage := 'confirm synthetic receipt send';
  v_result := public.finish_manual_carrier_receipt_send(
    v_account,v_logi,v_dispatch,'sent','wamid.olva.qa.synthetic',NULL,NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Finish transport receipt send failed: %',v_result;
  END IF;

  v_stage := 'never-processed order cannot be finalized or reopened';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'finalize',NULL);
  IF v_result->>'reason' IS DISTINCT FROM 'not_processed' THEN
    RAISE EXCEPTION 'Finalize without processing was not rejected: %',v_result;
  END IF;
  v_result := public.transition_manual_carrier_status(v_account,v_super,v_order,'reopen','QA reason');
  IF v_result->>'reason' IS DISTINCT FROM 'not_finalized' THEN
    RAISE EXCEPTION 'Reopen of a never-finalized order was not rejected: %',v_result;
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_carrier_status_events
             WHERE account_id=v_account AND order_id=v_order) THEN
    RAISE EXCEPTION 'Rejected transitions wrote audit events';
  END IF;

  v_stage := 'process directly without packaging or photo';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'process',NULL);
  IF v_result->>'status' IS DISTINCT FROM 'processed' OR v_result->>'changed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Receipt-based processing failed: %',v_result;
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_packaging_evidence
             WHERE account_id=v_account AND order_id=v_order) THEN
    RAISE EXCEPTION 'Unexpected packaging evidence created';
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_packaging_dispatches
             WHERE account_id=v_account AND order_id=v_order) THEN
    RAISE EXCEPTION 'Unexpected packaging template dispatch created';
  END IF;

  v_stage := 'finalize manual order';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'finalize',NULL);
  IF v_result->>'status' IS DISTINCT FROM 'finalized' OR v_result->>'changed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Receipt-based finalization failed: %',v_result;
  END IF;
  IF (SELECT count(*) FROM public.order_manual_carrier_status_events
      WHERE account_id=v_account AND order_id=v_order) <> 2 THEN
    RAISE EXCEPTION 'Expected exactly two manual progression audit events';
  END IF;
  IF EXISTS(SELECT 1 FROM public.order_shipments WHERE account_id=v_account) THEN
    RAISE EXCEPTION 'Manual flow unexpectedly created Shalom shipments';
  END IF;
  RAISE NOTICE 'OLVA_FINAL_FLOW_PASS: manual receipt, dispatch sent, processed, finalized, no packaging';
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'OLVA_FINAL_FLOW_FAIL stage=% sqlstate=% error=%',v_stage,SQLSTATE,SQLERRM;
END;
$qa$;
ROLLBACK;
