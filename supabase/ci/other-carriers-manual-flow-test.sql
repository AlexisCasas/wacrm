-- Other carriers: isolated, synthetic behavioral integration smoke.
-- PostgreSQL only, no Storage/Meta/WhatsApp/production credentials.
-- Runs against the ephemeral Supabase created by other-carriers-sql-qa.yml.
-- ON_ERROR_STOP=1 must be passed to psql. ROLLBACK ensures zero persistence.
BEGIN;

DO $qa$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_logi uuid := gen_random_uuid();
  v_account uuid;
  v_order uuid := gen_random_uuid();
  v_doc uuid := gen_random_uuid();
  v_result jsonb;
  v_events integer;
  v_dispatch uuid;
  v_locked boolean := false;
  v_stage text := 'fixture_auth';
BEGIN
  -- Auth trigger creates synthetic profiles/accounts just as the existing
  -- order-logistics-test.sql fixture does.
  INSERT INTO auth.users(id,email) VALUES
    (v_owner,'manual-qa-owner-' || v_owner::text || '@example.invalid'),
    (v_logi,'manual-qa-logi-' || v_logi::text || '@example.invalid');
  v_stage := 'fixture_account_lookup';
  SELECT account_id INTO STRICT v_account
    FROM public.profiles WHERE user_id=v_owner;
  -- Match the previously passing Shalom regression fixture: assign
  -- account membership before the operational role in separate statements.
  v_stage := 'fixture_logistics_membership';
  UPDATE public.profiles
     SET account_id=v_account, account_role='agent'
   WHERE user_id=v_logi;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FIXTURE_FAIL: operator profile not created';
  END IF;
  v_stage := 'fixture_logistics_role';
  UPDATE public.profiles
     SET operational_role='logistics'
   WHERE user_id=v_logi;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FIXTURE_FAIL: operator role not updated';
  END IF;
  v_stage := 'fixture_logistics_enabled';
  INSERT INTO public.order_integration_settings
    (account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
  VALUES (v_account,true,true,true)
  ON CONFLICT(account_id) DO UPDATE
    SET confirm_enabled=true,logistics_mvp_enabled=true,multiproduct_enabled=true;

  v_stage := 'fixture_order';
  INSERT INTO public.order_confirmations
    (id,account_id,conversation_id,customer_name,phone,product,quantity,price,
     destination,seller_name,confirmed_by_name,request_key,delivery_status)
  VALUES (v_order,v_account,NULL,'Cliente QA Olva','900000000',
    'Producto ficticio',1,10,'Lima','QA','QA','manual-qa-' || v_order::text,'held');

  -- Fail with a precise fixture diagnosis before calling service-role RPCs.
  -- Do not grant or bypass application permissions in this test.
  v_stage := 'fixture_assert_actor';
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.user_id = v_logi AND p.account_id = v_account
      AND p.operational_role = 'logistics'
      AND p.account_role IN ('owner','admin','agent')
  ) THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FIXTURE_FAIL: logistics actor profile/account/role mismatch';
  END IF;
  v_stage := 'fixture_assert_feature';
  IF NOT EXISTS (
    SELECT 1 FROM public.order_integration_settings s
    WHERE s.account_id = v_account AND s.logistics_mvp_enabled IS TRUE
  ) THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FIXTURE_FAIL: logistics feature disabled';
  END IF;
  v_stage := 'fixture_assert_order';
  IF NOT EXISTS (
    SELECT 1 FROM public.order_confirmations o
    WHERE o.id = v_order AND o.account_id = v_account
  ) THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FIXTURE_FAIL: synthetic order account mismatch';
  END IF;

  -- No tracking row means Shalom; manual packaging fails closed.
  IF EXISTS (SELECT 1 FROM public.order_tracking_modes
             WHERE account_id=v_account AND order_id=v_order) THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: unexpected tracking mode';
  END IF;
  v_stage := 'shalom_default_refusal';
  v_result := public.start_manual_carrier_packaging(v_account,v_logi,v_order,v_doc);
  IF v_result->>'reason' IS DISTINCT FROM 'manual_mode_required' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: Shalom fallback accepted manual packing: %',v_result;
  END IF;

  v_stage := 'configure_olva';
  v_result := public.configure_order_tracking_mode(v_account,v_logi,v_order,'manual',' Olva ');
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'changed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: configure Olva: %',v_result;
  END IF;
  IF (SELECT manual_agency_name FROM public.order_tracking_modes
      WHERE account_id=v_account AND order_id=v_order) IS DISTINCT FROM 'Olva' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: agency normalization';
  END IF;

  v_stage := 'configure_olva_replay';
  v_result := public.configure_order_tracking_mode(v_account,v_logi,v_order,'manual','Olva');
  IF v_result->>'changed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: repeated selection not idempotent: %',v_result;
  END IF;
  SELECT count(*) INTO v_events FROM public.order_tracking_mode_events
    WHERE account_id=v_account AND order_id=v_order;
  IF v_events<>1 THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: repeated selection wrote % audit events',v_events;
  END IF;

  v_stage := 'packing_without_receipt';
  v_result := public.start_manual_carrier_packaging(v_account,v_logi,v_order,v_doc);
  IF v_result->>'reason' IS DISTINCT FROM 'manual_receipt_required' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: missing boleta not blocked: %',v_result;
  END IF;

  v_stage := 'register_receipt';
  v_result := public.register_manual_carrier_document(
    v_account,v_logi,v_order,v_doc,'manual-qa-receipt',
    'account-' || v_account::text || '/orders/' || v_order::text || '/manual-carrier/qa.jpg',
    'qa.jpg','image/jpeg',1024,repeat('a',64));
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'created' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: register synthetic receipt: %',v_result;
  END IF;
  v_stage := 'receipt_replay';
  v_result := public.register_manual_carrier_document(
    v_account,v_logi,v_order,v_doc,'manual-qa-receipt',
    'account-' || v_account::text || '/orders/' || v_order::text || '/manual-carrier/qa.jpg',
    'qa.jpg','image/jpeg',1024,repeat('a',64));
  IF v_result->>'created' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: receipt replay not idempotent: %',v_result;
  END IF;

  v_stage := 'packing_start';
  v_result := public.start_manual_carrier_packaging(v_account,v_logi,v_order,v_doc);
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'changed' IS DISTINCT FROM 'true'
     OR v_result->>'status' IS DISTINCT FROM 'packing' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: start packing: %',v_result;
  END IF;
  v_stage := 'packing_replay';
  v_result := public.start_manual_carrier_packaging(v_account,v_logi,v_order,v_doc);
  IF v_result->>'changed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: packing replay not idempotent: %',v_result;
  END IF;

  v_stage := 'reject_transit_before_processed';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'mark_in_transit',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'false'
    OR v_result->>'reason' IS DISTINCT FROM 'not_processed' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: premature transit: %',v_result;
  END IF;
  v_stage := 'reject_destination_before_transit';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'mark_at_destination',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'false'
    OR v_result->>'reason' IS DISTINCT FROM 'not_in_transit' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: premature destination: %',v_result;
  END IF;
  -- Before a confirmed template send, a packing order must not finalize.
  v_stage := 'reject_finalize_while_packing';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'finalize',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'false'
     OR v_result->>'reason' IS DISTINCT FROM 'not_at_destination' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: premature finalization: %',v_result;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_manual_carrier_status_events
    WHERE account_id=v_account AND order_id=v_order
  ) THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: rejected finalization wrote an audit event';
  END IF;

  v_stage := 'lock_after_packing';
  -- The database must also enforce this guard, not just the UI.
  BEGIN
    v_result := public.configure_order_tracking_mode(v_account,v_logi,v_order,'manual','Mercosur');
  EXCEPTION WHEN SQLSTATE '23514' THEN
    v_locked := true;
  END;
  IF NOT v_locked THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: carrier changed after packing: %',v_result;
  END IF;
  IF (SELECT manual_agency_name FROM public.order_tracking_modes
      WHERE account_id=v_account AND order_id=v_order) IS DISTINCT FROM 'Olva' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: agency changed despite lock';
  END IF;
  -- One synthetic *database-only* dispatch. No provider, Storage or Meta.
  v_stage := 'claim_synthetic_template';
  v_result := public.claim_manual_packaging_dispatch(
    v_account,v_logi,v_order,'qa-olva-status-flow','embalaje_general','es');
  IF v_result->>'ok' IS DISTINCT FROM 'true' OR v_result->>'dispatch_id' IS NULL THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: claim synthetic dispatch: %',v_result;
  END IF;
  v_dispatch := (v_result->>'dispatch_id')::uuid;
  v_stage := 'mark_synthetic_sending';
  v_result := public.mark_manual_packaging_dispatch_sending(v_account,v_logi,v_dispatch);
  IF v_result->>'ok' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: mark synthetic sending: %',v_result;
  END IF;
  v_stage := 'confirm_synthetic_delivery';
  v_result := public.finish_manual_packaging_dispatch(
    v_account,v_logi,v_dispatch,'sent','wamid.qa.olva.synthetic',NULL,NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'order_status' IS DISTINCT FROM 'processed' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: synthetic confirmed dispatch: %',v_result;
  END IF;
  -- Explicit transition checks make each failing step unambiguous.
  v_stage := 'mark_in_transit';
  v_result := public.transition_manual_carrier_status(
    v_account,v_logi,v_order,'mark_in_transit',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'changed' IS DISTINCT FROM 'true'
     OR v_result->>'status' IS DISTINCT FROM 'in_transit' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: mark_in_transit: %',v_result;
  END IF;
  v_stage := 'mark_at_destination';
  v_result := public.transition_manual_carrier_status(
    v_account,v_logi,v_order,'mark_at_destination',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'changed' IS DISTINCT FROM 'true'
     OR v_result->>'status' IS DISTINCT FROM 'at_destination' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: mark_at_destination: %',v_result;
  END IF;
  v_stage := 'finalize_after_destination';
  v_result := public.transition_manual_carrier_status(
    v_account,v_logi,v_order,'finalize',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'true'
     OR v_result->>'changed' IS DISTINCT FROM 'true'
     OR v_result->>'status' IS DISTINCT FROM 'finalized' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: finalize_after_destination: %',v_result;
  END IF;
  v_stage := 'finalize_replay';
  v_result := public.transition_manual_carrier_status(v_account,v_logi,v_order,'finalize',NULL);
  IF v_result->>'ok' IS DISTINCT FROM 'true'
    OR v_result->>'changed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: finalized replay: %',v_result;
  END IF;
  SELECT count(*) INTO v_events FROM public.order_manual_carrier_status_events
    WHERE account_id=v_account AND order_id=v_order;
  IF v_events<>3 THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: expected 3 transition events, got %',v_events;
  END IF;
  IF (SELECT status FROM public.order_manual_carrier_packaging
      WHERE account_id=v_account AND order_id=v_order) IS DISTINCT FROM 'finalized' THEN
    RAISE EXCEPTION 'MANUAL_FLOW_FAIL: final status was not persisted';
  END IF;

  RAISE NOTICE 'MANUAL_FLOW_SQL_PASS: Shalom fallback, selection, receipt, packing, confirmed synthetic template, transit, destination, finalize, replay, audit';
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'MANUAL_FLOW_STAGE_FAIL stage=% sqlstate=% error=%', v_stage, SQLSTATE, SQLERRM;
END;
$qa$;

ROLLBACK;
