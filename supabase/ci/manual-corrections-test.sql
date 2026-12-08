-- OLVA-FIX-02: isolated, synthetic behavioural test of receipt withdrawal and packaging restart.
-- PostgreSQL only: no Storage, Meta, WhatsApp or production credentials. ROLLBACK = zero persistence.
-- Run with psql -v ON_ERROR_STOP=1 against the disposable Supabase created in CI.
BEGIN;

CREATE FUNCTION pg_temp.eq(p_label text, p_got text, p_want text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_want THEN
    RAISE EXCEPTION 'CORRECTIONS_FAIL: % (got %, wanted %)', p_label, p_got, p_want;
  END IF;
END; $f$;

-- Calls a statement expecting a SQLSTATE; returns 'ERR:<state>' or 'ok'.
CREATE FUNCTION pg_temp.try(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN
  EXECUTE p_sql;
  RETURN 'ok';
EXCEPTION WHEN OTHERS THEN
  RETURN 'ERR:' || SQLSTATE;
END; $f$;

DO $qa$
DECLARE
  v_owner uuid := gen_random_uuid(); v_logi uuid := gen_random_uuid(); v_sup uuid := gen_random_uuid();
  v_comm uuid := gen_random_uuid(); v_out uuid := gen_random_uuid();
  v_account uuid;
  v_o1 uuid := gen_random_uuid();  -- receipts
  v_o2 uuid := gen_random_uuid();  -- packaging, no template sent
  v_o3 uuid := gen_random_uuid();  -- packaging, processed
  v_o4 uuid := gen_random_uuid();  -- Shalom control (no tracking row)
  v_o5 uuid := gen_random_uuid();  -- uncertain dispatch
  v_d1 uuid := gen_random_uuid(); v_d2 uuid := gen_random_uuid(); v_d3 uuid := gen_random_uuid();
  v_d4 uuid := gen_random_uuid(); v_d5 uuid := gen_random_uuid(); v_d6 uuid := gen_random_uuid();
  v_d7 uuid := gen_random_uuid(); v_d8 uuid := gen_random_uuid();
  v_e1 uuid := gen_random_uuid(); v_e2 uuid := gen_random_uuid();
  v_r jsonb; v_disp uuid; v_disp2 uuid; v_t0 timestamptz; v_n integer;
  v_stage text := 'fixture';
BEGIN
  INSERT INTO auth.users(id,email) VALUES
    (v_owner,'corr-owner-'||v_owner||'@example.invalid'), (v_logi,'corr-logi-'||v_logi||'@example.invalid'),
    (v_sup,'corr-sup-'||v_sup||'@example.invalid'), (v_comm,'corr-comm-'||v_comm||'@example.invalid'),
    (v_out,'corr-out-'||v_out||'@example.invalid');
  SELECT account_id INTO STRICT v_account FROM public.profiles WHERE user_id=v_owner;
  UPDATE public.profiles SET account_id=v_account, account_role='agent' WHERE user_id IN (v_logi,v_sup,v_comm);
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=v_logi;
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id=v_sup;
  UPDATE public.profiles SET operational_role='commercial' WHERE user_id=v_comm;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
  VALUES (v_account,true,true,true)
  ON CONFLICT(account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true,multiproduct_enabled=true;
  INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
  SELECT o,v_account,NULL,'Cliente QA','900000000','Producto ficticio',1,10,'Lima','QA','QA','corr-'||o,'held'
    FROM unnest(ARRAY[v_o1,v_o2,v_o3,v_o4,v_o5]) AS o;
  FOR v_n IN 1..4 LOOP
    PERFORM public.configure_order_tracking_mode(v_account,v_logi,(ARRAY[v_o1,v_o2,v_o3,v_o5])[v_n],'manual','Olva');
  END LOOP;

  -- ======================= A. RECEIPT WITHDRAWAL =======================
  v_stage := 'A0 receipts';
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'corr-r1','account-'||v_account||'/orders/'||v_o1||'/manual-carrier/a.jpg','a.jpg','image/jpeg',1000,repeat('a',64));
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o1,v_d2,'corr-r2','account-'||v_account||'/orders/'||v_o1||'/manual-carrier/b.jpg','b.jpg','image/jpeg',1000,repeat('b',64));
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o1,v_d3,'corr-r3','account-'||v_account||'/orders/'||v_o1||'/manual-carrier/c.jpg','c.jpg','image/jpeg',1000,repeat('c',64));
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o1,v_d4,'corr-r4','account-'||v_account||'/orders/'||v_o1||'/manual-carrier/d.jpg','d.jpg','image/jpeg',1000,repeat('d',64));

  v_stage := 'A1 reason is mandatory';
  PERFORM pg_temp.eq('empty reason', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'w-1','   ')->>'reason','reason_required');
  PERFORM pg_temp.eq('long reason', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'w-1',repeat('x',501))->>'reason','reason_required');
  PERFORM pg_temp.eq('control chars', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'w-1',E'a\nb')->>'reason','reason_required');
  PERFORM pg_temp.eq('bad key', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'bad key','m')->>'reason','invalid_request');
  PERFORM pg_temp.eq('nothing written by refusals', (SELECT count(*)::text FROM public.order_manual_carrier_document_withdrawals),'0');

  v_stage := 'A2 withdraw an unsent receipt (logistics)';
  v_r := public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'w-1','Boleta de otro pedido');
  PERFORM pg_temp.eq('withdraw ok', v_r->>'ok'||'/'||(v_r->>'changed')||'/'||(v_r->>'was_sent'),'true/true/false');
  PERFORM pg_temp.eq('audit who/why', (SELECT actor_user_id::text||'|'||actor_role||'|'||reason FROM public.order_manual_carrier_document_withdrawals WHERE document_id=v_d1), v_logi::text||'|logistics|Boleta de otro pedido');
  PERFORM pg_temp.eq('original document kept', (SELECT count(*)::text FROM public.order_manual_carrier_documents WHERE id=v_d1),'1');
  v_stage := 'A3 idempotent: same key, and same receipt with another key';
  PERFORM pg_temp.eq('replay same key', (public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d1,'w-1','Boleta de otro pedido')->>'changed'),'false');
  PERFORM pg_temp.eq('replay other key', (public.withdraw_manual_carrier_document(v_account,v_sup,v_o1,v_d1,'w-1b','otra razon')->>'changed'),'false');
  PERFORM pg_temp.eq('still one row', (SELECT count(*)::text FROM public.order_manual_carrier_document_withdrawals WHERE document_id=v_d1),'1');
  PERFORM pg_temp.eq('key bound to another receipt', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d2,'w-1','m')->>'reason','request_key_conflict');

  v_stage := 'A4 withdrawn receipt can be neither sent nor used for packaging';
  PERFORM pg_temp.eq('claim send blocked by trigger', pg_temp.try(format('select public.claim_manual_carrier_receipt_send(%L,%L,%L,%L,%L)',v_account,v_logi,v_o1,v_d1,'send-w')), 'ERR:23514');
  PERFORM pg_temp.eq('no dispatch row was written', (SELECT count(*)::text FROM public.order_manual_carrier_receipt_dispatches WHERE document_id=v_d1),'0');
  PERFORM pg_temp.eq('start packaging refuses it (guard trigger; the existing function is unchanged)', pg_temp.try(format('select public.start_manual_carrier_packaging(%L,%L,%L,%L)',v_account,v_logi,v_o1,v_d1)),'ERR:23514');
  PERFORM pg_temp.eq('another receipt is fine to send', public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,v_d2,'send-ok')->>'ok','true');

  v_stage := 'A5 unreconciled dispatch blocks (claimed/sending/uncertain)';
  PERFORM pg_temp.eq('claimed blocks', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d2,'w-2','m')->>'reason','dispatch_unreconciled');
  SELECT id INTO v_disp FROM public.order_manual_carrier_receipt_dispatches WHERE document_id=v_d2;
  PERFORM public.mark_manual_carrier_receipt_sending(v_account,v_logi,v_disp);
  PERFORM pg_temp.eq('sending blocks', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d2,'w-2','m')->>'reason','dispatch_unreconciled');
  PERFORM public.finish_manual_carrier_receipt_send(v_account,v_logi,v_disp,'uncertain',NULL,NULL,'timeout');
  PERFORM pg_temp.eq('uncertain blocks (logistics)', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d2,'w-2','m')->>'reason','dispatch_unreconciled');
  PERFORM pg_temp.eq('uncertain blocks (supervisor too)', public.withdraw_manual_carrier_document(v_account,v_sup,v_o1,v_d2,'w-2','m',true)->>'reason','dispatch_unreconciled');
  PERFORM pg_temp.eq('nothing recorded', (SELECT count(*)::text FROM public.order_manual_carrier_document_withdrawals WHERE document_id=v_d2),'0');
  -- reconciled as NOT sent -> withdrawal becomes possible
  -- Mejora 2: resolution is Supervisor-only and a "not sent" needs the 10-minute wait (late Meta answers); age the attempt for the test.
  UPDATE public.order_manual_carrier_receipt_dispatches SET claimed_at=claimed_at-interval '20 minutes', sending_at=sending_at-interval '20 minutes', finished_at=finished_at-interval '20 minutes' WHERE id=v_disp;
  PERFORM public.resolve_manual_carrier_receipt_send(v_account,v_sup,v_o1,v_disp,'confirmed_not_sent','Verificado en Meta: no salio');
  PERFORM pg_temp.eq('after reconcile as not sent', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d2,'w-2','Duplicada')->>'changed','true');
  PERFORM pg_temp.eq('dispatch history intact', (SELECT status||'/'||resolution FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_disp),'failed/confirmed_not_sent');

  v_stage := 'A6 receipt already SENT: Supervisor review';
  v_r := public.claim_manual_carrier_receipt_send(v_account,v_logi,v_o1,v_d3,'send-3');
  v_disp := (v_r->>'dispatch_id')::uuid;
  PERFORM public.mark_manual_carrier_receipt_sending(v_account,v_logi,v_disp);
  PERFORM public.finish_manual_carrier_receipt_send(v_account,v_logi,v_disp,'sent','wamid.corr.1',NULL,NULL);
  PERFORM pg_temp.eq('logistics refused', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d3,'w-3','m')->>'reason','supervisor_review_required');
  PERFORM pg_temp.eq('supervisor needs acknowledgement', public.withdraw_manual_carrier_document(v_account,v_sup,v_o1,v_d3,'w-3','m')->>'reason','sent_acknowledgement_required');
  v_r := public.withdraw_manual_carrier_document(v_account,v_sup,v_o1,v_d3,'w-3','Boleta equivocada enviada',true);
  PERFORM pg_temp.eq('supervisor withdraws a sent receipt', (v_r->>'ok')||'/'||(v_r->>'was_sent'),'true/true');
  PERFORM pg_temp.eq('sent dispatch is NOT reverted', (SELECT status FROM public.order_manual_carrier_receipt_dispatches WHERE id=v_disp),'sent');
  PERFORM pg_temp.eq('supervisor marked', (SELECT actor_role||'/'||supervisor_reviewed::text FROM public.order_manual_carrier_document_withdrawals WHERE document_id=v_d3),'supervisor/true');

  v_stage := 'A7 receipt in use by packaging cannot be withdrawn';
  PERFORM pg_temp.eq('start', public.start_manual_carrier_packaging(v_account,v_logi,v_o1,v_d4)->>'ok','true');
  PERFORM pg_temp.eq('in use', public.withdraw_manual_carrier_document(v_account,v_logi,v_o1,v_d4,'w-4','m')->>'reason','receipt_in_use');
  PERFORM pg_temp.eq('direct write cannot select a withdrawn receipt', pg_temp.try(format('update public.order_manual_carrier_packaging set receipt_document_id=%L where order_id=%L',v_d1,v_o1)), 'ERR:23514');

  v_stage := 'A8 permissions and scope';
  PERFORM pg_temp.eq('commercial', pg_temp.try(format('select public.withdraw_manual_carrier_document(%L,%L,%L,%L,%L,%L)',v_account,v_comm,v_o1,v_d4,'w-x','m')),'ERR:42501');
  PERFORM pg_temp.eq('outsider (other account)', pg_temp.try(format('select public.withdraw_manual_carrier_document(%L,%L,%L,%L,%L,%L)',v_account,v_out,v_o1,v_d4,'w-x','m')),'ERR:42501');
  PERFORM pg_temp.eq('unknown actor', pg_temp.try(format('select public.withdraw_manual_carrier_document(%L,%L,%L,%L,%L,%L)',v_account,gen_random_uuid(),v_o1,v_d4,'w-x','m')),'ERR:42501');
  PERFORM pg_temp.eq('document of another order', public.withdraw_manual_carrier_document(v_account,v_logi,v_o2,v_d4,'w-y','m')->>'reason','document_not_found');
  PERFORM pg_temp.eq('Shalom order refused', public.withdraw_manual_carrier_document(v_account,v_logi,v_o4,v_d4,'w-z','m')->>'reason','manual_mode_required');
  PERFORM pg_temp.eq('browser roles cannot execute', (has_function_privilege('anon','public.withdraw_manual_carrier_document(uuid,uuid,uuid,uuid,text,text,boolean)','EXECUTE') OR has_function_privilege('authenticated','public.withdraw_manual_carrier_document(uuid,uuid,uuid,uuid,text,text,boolean)','EXECUTE'))::text,'false');

  v_stage := 'A9 history is append-only';
  PERFORM pg_temp.eq('update refused', pg_temp.try('update public.order_manual_carrier_document_withdrawals set reason=''x'''),'ERR:42501');
  PERFORM pg_temp.eq('delete refused', pg_temp.try('delete from public.order_manual_carrier_document_withdrawals'),'ERR:42501');
  PERFORM pg_temp.eq('three withdrawals recorded', (SELECT count(*)::text FROM public.order_manual_carrier_document_withdrawals),'3');

  -- ======================= B. PACKAGING RESTART =======================
  v_stage := 'B0 fixtures';
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o2,v_d5,'corr-r5','account-'||v_account||'/orders/'||v_o2||'/manual-carrier/e.jpg','e.jpg','image/jpeg',1000,repeat('e',64));
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o2,v_d6,'corr-r6','account-'||v_account||'/orders/'||v_o2||'/manual-carrier/f.jpg','f.jpg','image/jpeg',1000,repeat('f',64));
  PERFORM pg_temp.eq('start', public.start_manual_carrier_packaging(v_account,v_logi,v_o2,v_d5)->>'status','packing');
  PERFORM public.register_manual_packaging_evidence(v_account,v_logi,v_o2,v_e1,'corr-e1','account-'||v_account||'/orders/'||v_o2||'/manual-packaging-evidence/1.jpg','1.jpg','image/jpeg',1000,repeat('1',64));
  SELECT started_at INTO v_t0 FROM public.order_manual_carrier_packaging WHERE order_id=v_o2;

  v_stage := 'B1 restart before any template was sent (logistics)';
  PERFORM pg_temp.eq('reason required', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-1','  ')->>'reason','reason_required');
  v_r := public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-1','Foto de otro paquete');
  PERFORM pg_temp.eq('restart ok', (v_r->>'ok')||'/'||(v_r->>'changed')||'/'||(v_r->>'status'),'true/true/restarted');
  PERFORM pg_temp.eq('same packaging row kept', (SELECT count(*)::text||'/'||status FROM public.order_manual_carrier_packaging WHERE order_id=v_o2 GROUP BY status),'1/restarted');
  PERFORM pg_temp.eq('photo kept as history', (SELECT count(*)::text FROM public.order_manual_packaging_evidence WHERE id=v_e1),'1');
  PERFORM pg_temp.eq('audit', (SELECT actor_role||'|'||reason||'|'||prior_receipt_document_id::text||'|'||cardinality(historical_evidence_ids)::text FROM public.order_manual_packaging_restarts WHERE order_id=v_o2), 'logistics|Foto de otro paquete|'||v_d5||'|1');
  PERFORM pg_temp.eq('payment/voucher side untouched', (SELECT count(*)::text FROM public.order_logistics WHERE order_id=v_o2),'0');
  PERFORM pg_temp.eq('replay same key', (public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-1','Foto de otro paquete')->>'changed'),'false');
  PERFORM pg_temp.eq('second restart with new key', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-1b','otra')->>'reason','manual_packaging_not_started');
  PERFORM pg_temp.eq('key bound to another order', public.restart_manual_carrier_packaging(v_account,v_logi,v_o5,'rs-1','m')->>'reason','request_key_conflict');
  PERFORM pg_temp.eq('no photo upload while restarted', public.register_manual_packaging_evidence(v_account,v_logi,v_o2,v_e2,'corr-e2','account-'||v_account||'/orders/'||v_o2||'/manual-packaging-evidence/2.jpg','2.jpg','image/jpeg',1000,repeat('2',64))->>'reason','manual_packaging_not_started');
  PERFORM pg_temp.eq('no template while restarted', public.claim_manual_packaging_dispatch(v_account,v_logi,v_o2,'tpl-x','t','es')->>'reason','packaging_not_open');

  v_stage := 'B2 new cycle: choose a new valid receipt (the existing start function is unchanged)';
  PERFORM pg_temp.eq('existing start does not reopen a restarted row', public.start_manual_carrier_packaging(v_account,v_logi,v_o2,v_d6)->>'reason','packaging_already_started');
  PERFORM pg_temp.eq('reopen refused on a row that is not restarted', public.reopen_manual_carrier_packaging(v_account,v_logi,v_o1,v_d4)->>'reason','not_restarted');
  PERFORM pg_temp.eq('reopen needs a receipt of the order', public.reopen_manual_carrier_packaging(v_account,v_logi,v_o2,v_d4)->>'reason','manual_receipt_required');
  v_r := public.reopen_manual_carrier_packaging(v_account,v_sup,v_o2,v_d6);
  PERFORM pg_temp.eq('new cycle', (v_r->>'ok')||'/'||(v_r->>'changed')||'/'||(v_r->>'status'),'true/true/packing');
  PERFORM pg_temp.eq('new receipt and starter', (SELECT receipt_document_id::text||'|'||started_by::text FROM public.order_manual_carrier_packaging WHERE order_id=v_o2), v_d6::text||'|'||v_sup::text);
  PERFORM pg_temp.eq('old photo predates the new cycle (never reusable)', (SELECT (e.created_at < k.started_at)::text FROM public.order_manual_packaging_evidence e, public.order_manual_carrier_packaging k WHERE e.id=v_e1 AND k.order_id=v_o2),'true');
  PERFORM pg_temp.eq('cycle start moved', (SELECT (started_at > v_t0)::text FROM public.order_manual_carrier_packaging WHERE order_id=v_o2),'true');
  PERFORM pg_temp.eq('start replay idempotent', public.start_manual_carrier_packaging(v_account,v_sup,v_o2,v_d6)->>'changed','false');
  PERFORM pg_temp.eq('reopen replay changes nothing', public.reopen_manual_carrier_packaging(v_account,v_sup,v_o2,v_d6)->>'reason','not_restarted');
  PERFORM pg_temp.eq('mode stays locked', pg_temp.try(format('select public.configure_order_tracking_mode(%L,%L,%L,%L,%L)',v_account,v_logi,v_o2,'manual','Mercosur')),'ERR:23514');

  v_stage := 'B3 a failed dispatch does not block a restart';
  v_r := public.claim_manual_packaging_dispatch(v_account,v_logi,v_o2,'tpl-old','embalaje','es');
  v_disp := (v_r->>'dispatch_id')::uuid;
  PERFORM public.mark_manual_packaging_dispatch_sending(v_account,v_logi,v_disp);
  PERFORM public.finish_manual_packaging_dispatch(v_account,v_logi,v_disp,'failed',NULL,NULL,'meta_rejected');
  PERFORM pg_temp.eq('failed dispatch does not block restart', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-2','Receipt equivocado')->>'ok','true');
  PERFORM pg_temp.eq('reopen with the other receipt', public.reopen_manual_carrier_packaging(v_account,v_logi,v_o2,v_d5)->>'ok','true');
  PERFORM pg_temp.eq('new key accepted', public.claim_manual_packaging_dispatch(v_account,v_logi,v_o2,'tpl-new','embalaje','es')->>'ok','true');

  v_stage := 'B4 open or uncertain dispatch blocks the restart';
  SELECT id INTO v_disp FROM public.order_manual_packaging_dispatches WHERE request_key='tpl-new';
  PERFORM pg_temp.eq('claimed blocks', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-3','m')->>'reason','dispatch_unreconciled');
  PERFORM public.mark_manual_packaging_dispatch_sending(v_account,v_logi,v_disp);
  PERFORM pg_temp.eq('sending blocks', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-3','m')->>'reason','dispatch_unreconciled');
  PERFORM public.finish_manual_packaging_dispatch(v_account,v_logi,v_disp,'uncertain',NULL,NULL,'timeout');
  PERFORM pg_temp.eq('uncertain blocks (logistics)', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-3','m')->>'reason','dispatch_unreconciled');
  PERFORM pg_temp.eq('uncertain blocks (supervisor)', public.restart_manual_carrier_packaging(v_account,v_sup,v_o2,'rs-3','m')->>'reason','dispatch_unreconciled');
  PERFORM pg_temp.eq('order untouched', (SELECT status FROM public.order_manual_carrier_packaging WHERE order_id=v_o2),'packing');
  PERFORM public.resolve_manual_packaging_dispatch(v_account,v_logi,v_disp,'confirmed_not_sent');
  PERFORM pg_temp.eq('after reconcile as not sent', public.restart_manual_carrier_packaging(v_account,v_logi,v_o2,'rs-3','Conciliado')->>'ok','true');

  v_stage := 'B5 Procesado: a sent template is never reverted, restart refused for everyone';
  PERFORM public.register_manual_carrier_document(v_account,v_logi,v_o3,v_d7,'corr-r7','account-'||v_account||'/orders/'||v_o3||'/manual-carrier/g.jpg','g.jpg','image/jpeg',1000,repeat('7',64));
  PERFORM public.configure_order_tracking_mode(v_account,v_logi,v_o3,'manual','Olva');
  PERFORM public.start_manual_carrier_packaging(v_account,v_logi,v_o3,v_d7);
  v_r := public.claim_manual_packaging_dispatch(v_account,v_logi,v_o3,'tpl-p1','embalaje','es');
  v_disp := (v_r->>'dispatch_id')::uuid;
  PERFORM public.mark_manual_packaging_dispatch_sending(v_account,v_logi,v_disp);
  PERFORM pg_temp.eq('processed', public.finish_manual_packaging_dispatch(v_account,v_logi,v_disp,'sent','wamid.corr.p1',NULL,NULL)->>'order_status','processed');
  PERFORM pg_temp.eq('logistics refused', public.restart_manual_carrier_packaging(v_account,v_logi,v_o3,'rs-p','m')->>'reason','template_already_sent');
  PERFORM pg_temp.eq('supervisor refused too', public.restart_manual_carrier_packaging(v_account,v_sup,v_o3,'rs-p','m')->>'reason','template_already_sent');
  PERFORM pg_temp.eq('sent dispatch never rewritten', (SELECT status||'/'||wamid FROM public.order_manual_packaging_dispatches WHERE id=v_disp),'sent/wamid.corr.p1');
  PERFORM pg_temp.eq('packaging stays processed', (SELECT status FROM public.order_manual_carrier_packaging WHERE order_id=v_o3),'processed');
  PERFORM pg_temp.eq('no restart recorded', (SELECT count(*)::text FROM public.order_manual_packaging_restarts WHERE order_id=v_o3),'0');

  v_stage := 'B6 Finalizado is refused as well';
  PERFORM public.transition_manual_carrier_status(v_account,v_logi,v_o3,'finalize',NULL);
  PERFORM pg_temp.eq('finalized refused', public.restart_manual_carrier_packaging(v_account,v_sup,v_o3,'rs-f','m')->>'reason','template_already_sent');

  v_stage := 'B7 permissions and scope';
  PERFORM pg_temp.eq('commercial', pg_temp.try(format('select public.restart_manual_carrier_packaging(%L,%L,%L,%L,%L)',v_account,v_comm,v_o2,'rs-z','m')),'ERR:42501');
  PERFORM pg_temp.eq('outsider', pg_temp.try(format('select public.restart_manual_carrier_packaging(%L,%L,%L,%L,%L)',v_account,v_out,v_o2,'rs-z','m')),'ERR:42501');
  PERFORM pg_temp.eq('Shalom order', public.restart_manual_carrier_packaging(v_account,v_logi,v_o4,'rs-z','m')->>'reason','manual_mode_required');
  PERFORM pg_temp.eq('never started', public.restart_manual_carrier_packaging(v_account,v_logi,v_o5,'rs-z2','m')->>'reason','manual_packaging_not_started');
  PERFORM pg_temp.eq('browser roles cannot execute', (has_function_privilege('anon','public.restart_manual_carrier_packaging(uuid,uuid,uuid,text,text)','EXECUTE') OR has_function_privilege('authenticated','public.restart_manual_carrier_packaging(uuid,uuid,uuid,text,text)','EXECUTE') OR has_function_privilege('anon','public.reopen_manual_carrier_packaging(uuid,uuid,uuid,uuid)','EXECUTE') OR has_function_privilege('authenticated','public.reopen_manual_carrier_packaging(uuid,uuid,uuid,uuid)','EXECUTE'))::text,'false');
  PERFORM pg_temp.eq('restart history append-only', pg_temp.try('update public.order_manual_packaging_restarts set reason=''x'''),'ERR:42501');

  v_stage := 'C Shalom and payments untouched';
  PERFORM pg_temp.eq('no Shalom shipment rows', (SELECT count(*)::text FROM public.order_shipments WHERE account_id=v_account),'0');
  PERFORM pg_temp.eq('no logistics rows', (SELECT count(*)::text FROM public.order_logistics WHERE account_id=v_account),'0');
  PERFORM pg_temp.eq('no tracking row for the Shalom control', (SELECT count(*)::text FROM public.order_tracking_modes WHERE order_id=v_o4),'0');

  RAISE NOTICE 'MANUAL_CORRECTIONS_SQL_PASS';
EXCEPTION WHEN OTHERS THEN
  RAISE EXCEPTION 'MANUAL_CORRECTIONS_STAGE_FAIL stage=% sqlstate=% error=%', v_stage, SQLSTATE, SQLERRM;
END;
$qa$;

ROLLBACK;
