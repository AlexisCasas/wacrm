-- OLVA-RESOLUTION-01 (Mejora 2): isolated, synthetic behavioural test of the SUPERVISOR resolution of uncertain / orphan manual-carrier receipt sends.
-- PostgreSQL only: no Storage, Meta, WhatsApp or production credentials. ROLLBACK = zero persistence.
-- Run with psql -v ON_ERROR_STOP=1 against the disposable Supabase created in CI.
BEGIN;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'RESOLUTION_FAIL: % (got %, wanted %)', p_label, p_got, p_want;
  END IF;
END; $f$;

CREATE FUNCTION pg_temp.try(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END; $f$;

-- One more uncertain dispatch for (order, document): claim -> sending -> uncertain(code). Returns the dispatch id.
CREATE FUNCTION pg_temp.mk_uncertain(p_account uuid, p_actor uuid, p_order uuid, p_doc uuid, p_key text, p_code text) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  v_id := (public.claim_manual_carrier_receipt_send(p_account,p_actor,p_order,p_doc,p_key)->>'dispatch_id')::uuid;
  PERFORM public.mark_manual_carrier_receipt_sending(p_account,p_actor,v_id);
  PERFORM public.finish_manual_carrier_receipt_send(p_account,p_actor,v_id,'uncertain',NULL,NULL,p_code);
  RETURN v_id;
END; $f$;

CREATE FUNCTION pg_temp.age(p_dispatch uuid, p_minutes int) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE public.order_manual_carrier_receipt_dispatches
     SET claimed_at = claimed_at - make_interval(mins => p_minutes),
         sending_at = sending_at - make_interval(mins => p_minutes),
         finished_at = finished_at - make_interval(mins => p_minutes)
   WHERE id = p_dispatch;
END; $f$;

DO $qa$
DECLARE
  v_owner uuid := gen_random_uuid(); v_logi uuid := gen_random_uuid(); v_sup uuid := gen_random_uuid();
  v_comm uuid := gen_random_uuid(); v_out uuid := gen_random_uuid();
  v_account uuid; v_out_account uuid;
  v_contact uuid; v_conv uuid;
  v_o1 uuid := gen_random_uuid();
  d uuid[] := ARRAY(SELECT gen_random_uuid() FROM generate_series(1,12));
  v_r jsonb; v_a uuid; v_b uuid; v_c uuid; v_msg uuid; v_n integer;
  v_stage text := 'fixture';
BEGIN
  INSERT INTO auth.users(id,email) VALUES
    (v_owner,'res-owner-'||v_owner||'@example.invalid'), (v_logi,'res-logi-'||v_logi||'@example.invalid'),
    (v_sup,'res-sup-'||v_sup||'@example.invalid'), (v_comm,'res-comm-'||v_comm||'@example.invalid'),
    (v_out,'res-out-'||v_out||'@example.invalid');
  SELECT account_id INTO STRICT v_account FROM public.profiles WHERE user_id=v_owner;
  SELECT account_id INTO STRICT v_out_account FROM public.profiles WHERE user_id=v_out;
  UPDATE public.profiles SET account_id=v_account, account_role='agent' WHERE user_id IN (v_logi,v_sup,v_comm);
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_logi;
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id IN (v_sup, v_out);
  UPDATE public.profiles SET operational_role='commercial' WHERE user_id=v_comm;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
  VALUES (v_account,true,true,true), (v_out_account,true,true,true)
  ON CONFLICT(account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true,multiproduct_enabled=true;
  INSERT INTO public.contacts (user_id, account_id, phone, name) VALUES (v_owner, v_account, '519' || left(replace(v_owner::text, '-', ''), 8), 'QA') RETURNING id INTO v_contact;
  INSERT INTO public.conversations (user_id, account_id, contact_id) VALUES (v_owner, v_account, v_contact) RETURNING id INTO v_conv;
  INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
  VALUES (v_o1,v_account,v_conv,'Cliente QA','900000000','Producto ficticio',1,10,'Lima','QA','QA','res-'||v_o1,'held');
  PERFORM public.configure_order_tracking_mode(v_account,v_logi,v_o1,'manual','Olva');
  FOR v_n IN 1..12 LOOP
    PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o1,d[v_n],'res-r'||v_n,'account-'||v_account||'/orders/'||v_o1||'/manual-carrier/'||v_n||'.jpg',v_n||'.jpg','image/jpeg',1000,repeat(to_hex(v_n),64));
  END LOOP;

  -- ======================= 1. PERMISSIONS =======================
  v_stage := '1 supervisor only';
  v_a := pg_temp.mk_uncertain(v_account,v_logi,v_o1,d[1],'res-k1','timeout');
  PERFORM pg_temp.age(v_a, 20);
  PERFORM pg_temp.eq('logistics cannot resolve', pg_temp.try(format('select public.resolve_manual_carrier_receipt_send(%L,%L,%L,%L,%L,%L)',v_account,v_logi,v_o1,v_a,'confirmed_not_sent','Verificado sin rastro')),'ERR:42501');
  PERFORM pg_temp.eq('commercial cannot resolve', pg_temp.try(format('select public.resolve_manual_carrier_receipt_send(%L,%L,%L,%L,%L,%L)',v_account,v_comm,v_o1,v_a,'confirmed_not_sent','Verificado sin rastro')),'ERR:42501');
  PERFORM pg_temp.eq('other-account supervisor cannot resolve', pg_temp.try(format('select public.resolve_manual_carrier_receipt_send(%L,%L,%L,%L,%L,%L)',v_account,v_out,v_o1,v_a,'confirmed_not_sent','Verificado sin rastro')),'ERR:42501');
  PERFORM pg_temp.eq('unknown actor cannot resolve', pg_temp.try(format('select public.resolve_manual_carrier_receipt_send(%L,%L,%L,%L,%L,%L)',v_account,gen_random_uuid(),v_o1,v_a,'confirmed_not_sent','Verificado sin rastro')),'ERR:42501');
  PERFORM pg_temp.eq('logistics cannot flag', pg_temp.try(format('select public.flag_stale_manual_receipt_for_review(%L,%L,%L,%L,%L)',v_account,v_logi,v_o1,v_a,'motivo de prueba')),'ERR:42501');
  PERFORM pg_temp.eq('logistics cannot cancel claim', pg_temp.try(format('select public.cancel_abandoned_manual_receipt_claim(%L,%L,%L,%L,%L)',v_account,v_logi,v_o1,v_a,'motivo de prueba')),'ERR:42501');
  PERFORM pg_temp.eq('logistics cannot review', pg_temp.try(format('select public.manual_receipt_resolution_review(%L,%L,%L,%L)',v_account,v_logi,v_o1,d[1])),'ERR:42501');
  PERFORM pg_temp.eq('other-account supervisor cannot review', pg_temp.try(format('select public.manual_receipt_resolution_review(%L,%L,%L,%L)',v_account,v_out,v_o1,d[1])),'ERR:42501');
  PERFORM pg_temp.eq('still uncertain', (SELECT status FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_a),'uncertain');
  PERFORM pg_temp.eq('browser roles cannot execute', (SELECT bool_or(has_function_privilege(r, f, 'EXECUTE'))::text FROM unnest(ARRAY['anon','authenticated']) r,
    unnest(ARRAY['public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text)','public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text)',
      'public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text)','public.manual_receipt_resolution_review(uuid,uuid,uuid,uuid)',
      'public.order_logistics_require_supervisor(uuid,uuid)','public.manual_receipt_dispatch_evidence(uuid,uuid,uuid,text)']) f),'false');

  -- ======================= 2. REASON =======================
  v_stage := '2 mandatory reason';
  PERFORM pg_temp.eq('short reason', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent','corto')->>'reason','reason_required');
  PERFORM pg_temp.eq('blank reason', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent','         ')->>'reason','reason_required');
  PERFORM pg_temp.eq('control chars', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent',E'motivo\nlargo valido')->>'reason','reason_required');
  PERFORM pg_temp.eq('long reason', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent',repeat('x',501))->>'reason','reason_required');
  PERFORM pg_temp.eq('bad resolution', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'whatever','Motivo suficiente')->>'reason','invalid_resolution');
  PERFORM pg_temp.eq('sent needs wamid', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_sent','Motivo suficiente')->>'reason','wamid_required');
  PERFORM pg_temp.eq('flag short reason', public.flag_stale_manual_receipt_for_review(v_account,v_sup,v_o1,v_a,'corto')->>'reason','reason_required');
  PERFORM pg_temp.eq('cancel short reason', public.cancel_abandoned_manual_receipt_claim(v_account,v_sup,v_o1,v_a,'corto')->>'reason','reason_required');
  PERFORM pg_temp.eq('nothing recorded by refusals', (SELECT count(*)::text FROM public.order_manual_carrier_receipt_resolution_events WHERE dispatch_id=v_a),'0');

  -- ======================= 3. NOT SENT =======================
  v_stage := '3 not sent needs the wait and no trace';
  v_b := pg_temp.mk_uncertain(v_account,v_logi,v_o1,d[2],'res-k2','timeout');
  v_r := public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_not_sent','Verificado en la conversacion');
  PERFORM pg_temp.eq('too recent', v_r->>'reason','too_recent');
  PERFORM pg_temp.eq('wait reported', (((v_r->>'wait_seconds')::int) BETWEEN 1 AND 600)::text,'true');
  PERFORM pg_temp.eq('still uncertain', (SELECT status FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_b),'uncertain');
  v_r := public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent','Verificado en la conversacion');
  PERFORM pg_temp.eq('aged + no trace resolves', (v_r->>'ok')||'/'||(v_r->>'changed')||'/'||(v_r->>'status')||'/'||(v_r->>'evidence_level'),'true/true/failed/no_trace');
  PERFORM pg_temp.eq('audit has who/why/evidence', (SELECT actor_user_id::text||'|'||resolution||'|'||reason||'|'||(evidence->>'level') FROM public.order_manual_carrier_receipt_resolution_events WHERE dispatch_id=v_a),
    v_sup::text||'|confirmed_not_sent|Verificado en la conversacion|no_trace');
  PERFORM pg_temp.eq('row resolved by supervisor', (SELECT status||'|'||resolved_by::text||'|'||error_code FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_a), 'failed|'||v_sup::text||'|confirmed_not_sent');
  v_stage := '3b idempotent replay and no flip';
  PERFORM pg_temp.eq('same resolution again', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent','Verificado en la conversacion')->>'changed','false');
  PERFORM pg_temp.eq('still one audit event', (SELECT count(*)::text FROM public.order_manual_carrier_receipt_resolution_events WHERE dispatch_id=v_a),'1');
  PERFORM pg_temp.eq('cannot flip to sent', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_sent','Motivo suficiente','wamid.HBgLFLIPFLIP0001')->>'reason','not_uncertain');
  PERFORM pg_temp.eq('late provider answer cannot revive it', public.finish_manual_carrier_receipt_send(v_account,v_logi,v_a,'sent','wamid.HBgLLATELATE0001',NULL,NULL)->>'reason','invalid_transition');
  PERFORM pg_temp.eq('row stays failed', (SELECT status FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_a),'failed');
  v_stage := '3c after not sent a NEW send is possible only through a new claim (never automatic)';
  PERFORM pg_temp.eq('no open dispatch left on doc 1', (SELECT count(*)::text FROM public.order_manual_carrier_receipt_dispatches WHERE document_id=d[1] AND status IN ('claimed','sending','uncertain')),'0');
  PERFORM pg_temp.eq('manual new claim works', public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,d[1],'res-k1-retry')->>'ok','true');

  -- ======================= 4. SENT =======================
  v_stage := '4 sent needs evidence';
  PERFORM pg_temp.eq('no trace, wamid made up', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_sent','Motivo suficiente','wamid.HBgLINVENTED0001')->>'reason','evidence_insufficient');
  PERFORM pg_temp.eq('still uncertain', (SELECT status FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_b),'uncertain');
  INSERT INTO public.messages (conversation_id, sender_type, content_type, content_text, message_id, status)
    VALUES (v_conv, 'agent', 'document', 'synthetic receipt', 'wamid.HBgLVERIFIED0001', 'sent') RETURNING id INTO v_msg;
  PERFORM pg_temp.eq('other wamid still insufficient', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_sent','Motivo suficiente','wamid.HBgLINVENTED0001')->>'reason','evidence_insufficient');
  PERFORM pg_temp.eq('not sent contradicted by a live message', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_not_sent','Motivo suficiente')->>'detail','message_found');
  v_r := public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_sent','Visto en la conversacion','wamid.HBgLVERIFIED0001');
  PERFORM pg_temp.eq('verified resolves', (v_r->>'ok')||'/'||(v_r->>'status')||'/'||(v_r->>'evidence_level'),'true/sent/verified');
  PERFORM pg_temp.eq('row sent and linked to the message', (SELECT status||'|'||wamid||'|'||message_row_id::text||'|'||resolution FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_b),
    'sent|wamid.HBgLVERIFIED0001|'||v_msg::text||'|confirmed_sent');
  PERFORM pg_temp.eq('replay changed=false', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_sent','Visto en la conversacion','wamid.HBgLVERIFIED0001')->>'changed','false');
  PERFORM pg_temp.eq('cannot flip sent to not sent', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_not_sent','Motivo suficiente')->>'reason','not_uncertain');
  PERFORM pg_temp.eq('audit evidence verified', (SELECT evidence->>'level' FROM public.order_manual_carrier_receipt_resolution_events WHERE dispatch_id=v_b),'verified');
  PERFORM pg_temp.eq('a second send on this document is blocked (one-sent)', public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,d[2],'res-k2-again')->>'reason','document_already_sent');

  v_stage := '4b message marked failed contradicts';
  v_c := pg_temp.mk_uncertain(v_account,v_logi,v_o1,d[3],'res-k3','timeout');
  INSERT INTO public.messages (conversation_id, sender_type, content_type, content_text, message_id, status)
    VALUES (v_conv, 'agent', 'image', 'synthetic receipt', 'wamid.HBgLFAILED00001', 'failed');
  PERFORM pg_temp.eq('failed message cannot confirm sent', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_c,'confirmed_sent','Motivo suficiente','wamid.HBgLFAILED00001')->>'detail','message_marked_failed');
  PERFORM pg_temp.age(v_c, 20);
  PERFORM pg_temp.eq('failed candidate allows not sent (provider_failed)', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_c,'confirmed_not_sent','Meta lo marco como fallido')->>'evidence_level','provider_failed');

  -- ======================= 5. PROVIDER ACCEPTED BUT NOT SAVED =======================
  v_stage := '5 persist_failed (Meta accepted the message)';
  v_a := pg_temp.mk_uncertain(v_account,v_logi,v_o1,d[4],'res-k4','persist_failed');
  PERFORM pg_temp.age(v_a, 20);
  PERFORM pg_temp.eq('not sent contradicted by provider acceptance', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_not_sent','Motivo suficiente')->>'detail','provider_accepted');
  PERFORM pg_temp.eq('malformed wamid refused', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_sent','Motivo suficiente','abc')->>'reason','evidence_insufficient');
  v_r := public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_a,'confirmed_sent','Meta acepto, verificado en el panel','wamid.HBgLPROVIDER0001');
  PERFORM pg_temp.eq('provider reported resolves', (v_r->>'ok')||'/'||(v_r->>'evidence_level'),'true/provider_reported');
  v_stage := '5b the same wamid cannot be attached to a second dispatch';
  v_b := pg_temp.mk_uncertain(v_account,v_logi,v_o1,d[5],'res-k5','persist_failed');
  PERFORM pg_temp.eq('wamid in use', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_sent','Motivo suficiente','wamid.HBgLPROVIDER0001')->>'reason','wamid_in_use');
  PERFORM pg_temp.eq('second dispatch untouched', (SELECT status FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_b),'uncertain');

  -- ======================= 6. ORPHAN SENDING / ABANDONED CLAIM =======================
  v_stage := '6 orphan sending -> uncertain (review only)';
  v_a := (public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,d[6],'res-k6')->>'dispatch_id')::uuid;
  PERFORM pg_temp.eq('claimed cannot be flagged as interrupted', public.flag_stale_manual_receipt_for_review(v_account,v_sup,v_o1,v_a,'Motivo suficiente')->>'reason','not_sending');
  PERFORM pg_temp.eq('fresh claim cannot be cancelled', public.cancel_abandoned_manual_receipt_claim(v_account,v_sup,v_o1,v_a,'Motivo suficiente')->>'reason','not_stale');
  PERFORM pg_temp.age(v_a, 6);
  v_r := public.cancel_abandoned_manual_receipt_claim(v_account,v_sup,v_o1,v_a,'Reserva abandonada, nada salio');
  PERFORM pg_temp.eq('abandoned claim cancelled', (v_r->>'changed')||'/'||(SELECT status||'/'||error_code FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_a),'true/failed/abandoned_claim');
  PERFORM pg_temp.eq('cancel replay', public.cancel_abandoned_manual_receipt_claim(v_account,v_sup,v_o1,v_a,'Reserva abandonada, nada salio')->>'changed','false');
  PERFORM pg_temp.eq('claim audit', (SELECT actor_user_id::text FROM public.order_manual_receipt_claim_cancellations WHERE dispatch_id=v_a),v_sup::text);
  v_b := (public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,d[7],'res-k7')->>'dispatch_id')::uuid;
  PERFORM public.mark_manual_carrier_receipt_sending(v_account,v_logi,v_b);
  PERFORM pg_temp.eq('fresh sending cannot be flagged', public.flag_stale_manual_receipt_for_review(v_account,v_sup,v_o1,v_b,'Motivo suficiente')->>'reason','not_stale');
  PERFORM pg_temp.eq('sending cannot be resolved directly', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_b,'confirmed_not_sent','Motivo suficiente')->>'reason','not_uncertain');
  UPDATE public.order_manual_carrier_receipt_dispatches SET claimed_at=claimed_at-interval '6 minutes', sending_at=sending_at-interval '6 minutes' WHERE id=v_b;
  v_r := public.flag_stale_manual_receipt_for_review(v_account,v_sup,v_o1,v_b,'Proceso interrumpido sin respuesta');
  PERFORM pg_temp.eq('orphan sending flagged', (v_r->>'status')||'/'||(SELECT error_code FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_b),'uncertain/interrupted_send');
  PERFORM pg_temp.eq('flag replay', public.flag_stale_manual_receipt_for_review(v_account,v_sup,v_o1,v_b,'Proceso interrumpido sin respuesta')->>'changed','false');
  PERFORM pg_temp.eq('flag audit', (SELECT actor_user_id::text FROM public.order_manual_receipt_interruption_events WHERE dispatch_id=v_b),v_sup::text);
  PERFORM pg_temp.eq('flagging does not send or mark sent', (SELECT count(*)::text FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_b AND status='sent'),'0');

  -- ======================= 7. SENT RECEIPTS ARE NEVER TOUCHED =======================
  v_stage := '7 correctly sent receipts';
  v_c := (public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,d[8],'res-k8')->>'dispatch_id')::uuid;
  PERFORM public.mark_manual_carrier_receipt_sending(v_account,v_logi,v_c);
  PERFORM public.finish_manual_carrier_receipt_send(v_account,v_logi,v_c,'sent','wamid.HBgLNORMALSENT01',NULL,NULL);
  PERFORM pg_temp.age(v_c, 30);
  PERFORM pg_temp.eq('resolve refuses a sent dispatch', public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_c,'confirmed_not_sent','Motivo suficiente')->>'reason','not_uncertain');
  PERFORM pg_temp.eq('flag refuses a sent dispatch', public.flag_stale_manual_receipt_for_review(v_account,v_sup,v_o1,v_c,'Motivo suficiente')->>'reason','not_sending');
  PERFORM pg_temp.eq('cancel refuses a sent dispatch', public.cancel_abandoned_manual_receipt_claim(v_account,v_sup,v_o1,v_c,'Motivo suficiente')->>'reason','not_claimed');
  PERFORM pg_temp.eq('sent dispatch unchanged', (SELECT status||'|'||wamid||'|'||COALESCE(resolution,'-') FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_c),'sent|wamid.HBgLNORMALSENT01|-');
  PERFORM pg_temp.eq('another account cannot see it in a review', pg_temp.try(format('select public.manual_receipt_resolution_review(%L,%L,%L,%L)',v_out_account,v_out,v_o1,d[8])),'ERR:42501');

  -- ======================= 8. REVIEW MODEL =======================
  v_stage := '8 review read model';
  v_r := public.manual_receipt_resolution_review(v_account,v_sup,v_o1,d[7]);
  PERFORM pg_temp.eq('review ok', v_r->>'ok','true');
  PERFORM pg_temp.eq('review carries document and dispatch', (v_r->'document'->>'original_filename')||'/'||jsonb_array_length(v_r->'dispatches'),'7.jpg/1');
  PERFORM pg_temp.eq('review shows actor and evidence', ((v_r->'dispatches'->0->>'actor_name') IS NOT NULL AND (v_r->'dispatches'->0->'evidence'->>'age_seconds') IS NOT NULL)::text,'true');
  PERFORM pg_temp.eq('review offers resolve for uncertain', (v_r->'dispatches'->0->>'can_resolve'),'true');
  PERFORM pg_temp.eq('review history lists the interruption', (jsonb_array_length(v_r->'dispatches'->0->'history'))::text,'1');
  PERFORM pg_temp.eq('review of a missing document', public.manual_receipt_resolution_review(v_account,v_sup,v_o1,gen_random_uuid())->>'reason','not_found');

  -- ======================= 9. NOTHING ELSE MOVED =======================
  v_stage := '9 scope';
  PERFORM pg_temp.eq('no Shalom shipment rows', (SELECT count(*)::text FROM public.order_shipments WHERE account_id=v_account),'0');
  PERFORM pg_temp.eq('no logistics rows', (SELECT count(*)::text FROM public.order_logistics WHERE account_id=v_account),'0');

  RAISE NOTICE 'MANUAL_RECEIPT_RESOLUTION_SQL_PASS';
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'MANUAL_RECEIPT_RESOLUTION_STAGE_FAIL stage=% sqlstate=% error=%', v_stage, SQLSTATE, SQLERRM;
END;
$qa$;

ROLLBACK;
