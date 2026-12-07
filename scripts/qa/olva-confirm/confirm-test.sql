-- PR #301 behaviour QA on a DISPOSABLE database. Records every case and fails at the end if any is wrong. ROLLBACK = no persistence.
BEGIN;
CREATE TEMP TABLE qa(n serial, area text, label text, got text, want text);
CREATE FUNCTION pg_temp.eq(a text, l text, g text, w text) RETURNS void LANGUAGE sql AS 'INSERT INTO qa(area,label,got,want) VALUES (a,l,g,w)';
CREATE FUNCTION pg_temp.try(p_sql text) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN EXECUTE p_sql; RETURN 'ok'; EXCEPTION WHEN OTHERS THEN RETURN 'ERR:' || SQLSTATE; END; $f$;

DO $qa$
DECLARE
  owner uuid := gen_random_uuid(); logi uuid := gen_random_uuid(); sup uuid := gen_random_uuid();
  comm uuid := gen_random_uuid(); viewer uuid := gen_random_uuid(); outsider uuid := gen_random_uuid();
  acc uuid; o uuid[] := '{}'; d uuid[] := '{}'; e uuid[] := '{}'; id uuid; i int; r jsonb; old_photo uuid; disp uuid;
  msgs bigint; n_disp bigint; n_rdisp bigint;
  confirm text := 'select public.confirm_manual_carrier_packaging(%L,%L,%L,%L,%L)';
BEGIN
  INSERT INTO auth.users(id,email) SELECT u, 'c-'||u||'@example.invalid' FROM unnest(ARRAY[owner,logi,sup,comm,viewer,outsider]) u;
  SELECT account_id INTO STRICT acc FROM public.profiles WHERE user_id=owner;
  UPDATE public.profiles SET account_id=acc, account_role='agent' WHERE user_id IN (logi,sup,comm);
  UPDATE public.profiles SET account_id=acc, account_role='viewer' WHERE user_id=viewer;
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id IN (logi,viewer);
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id=sup;
  UPDATE public.profiles SET operational_role='commercial' WHERE user_id=comm;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled)
    VALUES (acc,true,true,true) ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=true;
  -- orders: 1 main, 2 supervisor, 3 restart cycle, 4 never started, 5 dispatch states, 6 not manual
  FOR i IN 1..6 LOOP
    o := o || gen_random_uuid(); d := d || gen_random_uuid(); e := e || gen_random_uuid();
    INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
      VALUES (o[i],acc,NULL,'Cliente QA','900000000','Producto',1,10,'Lima','QA','QA','c-'||o[i],'held');
    IF i < 6 THEN
      PERFORM public.configure_order_tracking_mode(acc,logi,o[i],'manual','Olva');
      PERFORM public.register_manual_carrier_document(acc,logi,o[i],d[i],'doc-'||i,'account-'||acc||'/orders/'||o[i]||'/manual-carrier/a.jpg','a.jpg','image/jpeg',1000,repeat('a',64));
      IF i <> 4 THEN
        PERFORM public.start_manual_carrier_packaging(acc,logi,o[i],d[i]);
        PERFORM public.register_manual_packaging_evidence(acc,logi,o[i],e[i],'photo-'||i,'account-'||acc||'/orders/'||o[i]||'/manual-packaging-evidence/p.jpg','p.jpg','image/jpeg',1000,repeat('b',64));
      END IF;
    END IF;
  END LOOP;
  SELECT count(*) INTO msgs FROM public.messages;
  SELECT count(*) INTO n_disp FROM public.order_manual_packaging_dispatches;
  SELECT count(*) INTO n_rdisp FROM public.order_manual_carrier_receipt_dispatches;

  -- Permissions
  PERFORM pg_temp.eq('permisos','commercial refused', pg_temp.try(format(confirm,acc,comm,o[1],e[1],'k-x')),'ERR:42501');
  PERFORM pg_temp.eq('permisos','viewer refused', pg_temp.try(format(confirm,acc,viewer,o[1],e[1],'k-x')),'ERR:42501');
  PERFORM pg_temp.eq('permisos','other account refused', pg_temp.try(format(confirm,acc,outsider,o[1],e[1],'k-x')),'ERR:42501');
  PERFORM pg_temp.eq('permisos','browser roles cannot execute the RPC', (has_function_privilege('anon','public.confirm_manual_carrier_packaging(uuid,uuid,uuid,uuid,text)','EXECUTE') OR has_function_privilege('authenticated','public.confirm_manual_carrier_packaging(uuid,uuid,uuid,uuid,text)','EXECUTE'))::text,'false');

  -- Mandatory photo
  PERFORM pg_temp.eq('foto','no photo', public.confirm_manual_carrier_packaging(acc,logi,o[1],NULL,'k-1')->>'reason','invalid_request');
  PERFORM pg_temp.eq('foto','unknown photo', public.confirm_manual_carrier_packaging(acc,logi,o[1],gen_random_uuid(),'k-1')->>'reason','current_cycle_photo_required');
  PERFORM pg_temp.eq('foto','photo of another order', public.confirm_manual_carrier_packaging(acc,logi,o[1],e[2],'k-1')->>'reason','current_cycle_photo_required');
  old_photo := e[3];
  PERFORM public.restart_manual_carrier_packaging(acc,logi,o[3],'rs-3','error');
  PERFORM pg_temp.eq('foto','restarted cycle cannot be confirmed', public.confirm_manual_carrier_packaging(acc,logi,o[3],old_photo,'k-3')->>'reason','not_packing');
  PERFORM public.reopen_manual_carrier_packaging(acc,logi,o[3],d[3]);
  PERFORM pg_temp.eq('foto','photo of the previous cycle', public.confirm_manual_carrier_packaging(acc,logi,o[3],old_photo,'k-3')->>'reason','current_cycle_photo_required');
  PERFORM pg_temp.eq('estado','never started', public.confirm_manual_carrier_packaging(acc,logi,o[4],e[4],'k-4')->>'reason','not_packing');
  PERFORM pg_temp.eq('estado','not a manual order (Shalom side)', public.confirm_manual_carrier_packaging(acc,logi,o[6],e[1],'k-6')->>'reason','manual_mode_required');

  -- Existing WhatsApp attempts
  disp := (public.claim_manual_packaging_dispatch(acc,logi,o[5],'s-5','pedido_embalado_listo','es')->>'dispatch_id')::uuid;
  PERFORM pg_temp.eq('envio','claimed send blocks confirm', public.confirm_manual_carrier_packaging(acc,logi,o[5],e[5],'k-5')->>'reason','dispatch_exists_or_unreconciled');
  PERFORM public.mark_manual_packaging_dispatch_sending(acc,logi,disp);
  PERFORM public.finish_manual_packaging_dispatch(acc,logi,disp,'uncertain',NULL,NULL,'timeout');
  PERFORM pg_temp.eq('envio','uncertain send blocks confirm', public.confirm_manual_carrier_packaging(acc,logi,o[5],e[5],'k-5')->>'reason','dispatch_exists_or_unreconciled');
  n_disp := n_disp + 1;

  -- Processed + idempotency
  r := public.confirm_manual_carrier_packaging(acc,logi,o[1],e[1],'k-1');
  PERFORM pg_temp.eq('procesado','logistics confirms', (r->>'ok')||'/'||(r->>'replay')||'/'||(r->>'status'),'true/false/processed');
  PERFORM pg_temp.eq('procesado','stored status', (SELECT status FROM public.order_manual_carrier_packaging WHERE order_id=o[1]),'processed');
  PERFORM pg_temp.eq('procesado','audit actor and photo', (SELECT actor_user_id::text||evidence_id::text FROM public.order_manual_packaging_confirmations WHERE order_id=o[1]), logi::text||e[1]::text);
  PERFORM pg_temp.eq('idempotencia','same key replays', public.confirm_manual_carrier_packaging(acc,logi,o[1],e[1],'k-1')->>'replay','true');
  PERFORM pg_temp.eq('idempotencia','new key on processed order', public.confirm_manual_carrier_packaging(acc,logi,o[1],e[1],'k-1b')->>'reason','not_packing');
  PERFORM pg_temp.eq('idempotencia','key reused on another order', public.confirm_manual_carrier_packaging(acc,logi,o[2],e[2],'k-1')->>'reason','request_key_conflict');
  PERFORM pg_temp.eq('idempotencia','one audit row', (SELECT count(*)::text FROM public.order_manual_packaging_confirmations WHERE order_id=o[1]),'1');
  PERFORM pg_temp.eq('permisos','supervisor confirms', public.confirm_manual_carrier_packaging(acc,sup,o[2],e[2],'k-2')->>'ok','true');

  -- After Processed
  PERFORM pg_temp.eq('procesado','template send refused afterwards', public.claim_manual_packaging_dispatch(acc,logi,o[1],'s-1','pedido_embalado_listo','es')->>'reason','packaging_not_open');
  PERFORM pg_temp.eq('procesado','restart refused afterwards', public.restart_manual_carrier_packaging(acc,logi,o[1],'rs-1','x')->>'ok','false');
  PERFORM pg_temp.eq('procesado','receipt cannot be withdrawn', public.withdraw_manual_carrier_document(acc,logi,o[1],d[1],'w-1','x')->>'reason','receipt_in_use');
  r := public.transition_manual_carrier_status(acc,logi,o[1],'finalize');
  PERFORM pg_temp.eq('procesado','an internally confirmed order can be FINALIZED', COALESCE(r->>'status', r->>'reason'),'finalized');

  PERFORM pg_temp.eq('finalizado','status event recorded', (SELECT count(*)::text FROM public.order_manual_carrier_status_events WHERE order_id=o[1] AND to_status='finalized'),'1');
  PERFORM pg_temp.eq('finalizado','finalize twice changes nothing', public.transition_manual_carrier_status(acc,logi,o[1],'finalize')->>'changed','false');
  PERFORM pg_temp.eq('finalizado','supervisor reopens', public.transition_manual_carrier_status(acc,sup,o[1],'reopen','revision')->>'status','processed');
  PERFORM pg_temp.eq('finalizado','finalizes again after reopen', public.transition_manual_carrier_status(acc,logi,o[1],'finalize')->>'status','finalized');
  PERFORM pg_temp.eq('finalizado','packing order cannot be finalized', public.transition_manual_carrier_status(acc,logi,o[3],'finalize')->>'reason','not_processed');
  -- Processed with neither a sent template nor a confirmation stays blocked (validation not weakened).
  UPDATE public.order_manual_carrier_packaging SET status='processed' WHERE order_id=o[3];
  PERFORM pg_temp.eq('finalizado','processed without any evidence stays blocked', public.transition_manual_carrier_status(acc,logi,o[3],'finalize')->>'reason','confirmed_template_required');
  -- A confirmation of another cycle is not evidence.
  UPDATE public.order_manual_carrier_packaging SET started_at=started_at+interval '1 second' WHERE order_id=o[2];
  PERFORM pg_temp.eq('finalizado','confirmation of another cycle does not count', public.transition_manual_carrier_status(acc,sup,o[2],'finalize')->>'reason','confirmed_template_required');
  UPDATE public.order_manual_carrier_packaging SET started_at=started_at-interval '1 second' WHERE order_id=o[2];
  PERFORM pg_temp.eq('finalizado','current-cycle confirmation counts', public.transition_manual_carrier_status(acc,sup,o[2],'finalize')->>'status','finalized');

  -- No WhatsApp
  PERFORM pg_temp.eq('whatsapp','no message rows', (SELECT count(*)::text FROM public.messages), msgs::text);
  PERFORM pg_temp.eq('whatsapp','no packaging dispatch created by confirm', (SELECT count(*)::text FROM public.order_manual_packaging_dispatches), n_disp::text);
  PERFORM pg_temp.eq('whatsapp','no receipt dispatch', (SELECT count(*)::text FROM public.order_manual_carrier_receipt_dispatches), n_rdisp::text);

  -- Audit table protection
  PERFORM pg_temp.eq('auditoria','update refused', pg_temp.try('update public.order_manual_packaging_confirmations set request_key=''z'''),'ERR:42501');
  PERFORM pg_temp.eq('auditoria','delete refused', pg_temp.try('delete from public.order_manual_packaging_confirmations'),'ERR:42501');
  PERFORM pg_temp.eq('auditoria','service_role has no direct writes (FIX-02 convention)', (has_table_privilege('service_role','public.order_manual_packaging_confirmations','INSERT') OR has_table_privilege('service_role','public.order_manual_packaging_confirmations','TRUNCATE'))::text,'false');

  PERFORM pg_temp.eq('auditoria','service_role keeps no UPDATE/DELETE/REFERENCES/TRIGGER', has_table_privilege('service_role','public.order_manual_packaging_confirmations','UPDATE,DELETE,REFERENCES,TRIGGER')::text,'false');
  PERFORM pg_temp.eq('auditoria','service_role can still read', has_table_privilege('service_role','public.order_manual_packaging_confirmations','SELECT')::text,'true');
  PERFORM pg_temp.eq('permisos','finalize RPC closed to browser roles', (has_function_privilege('authenticated','public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)','EXECUTE') OR has_function_privilege('anon','public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)','EXECUTE'))::text,'false');

  -- RLS as real browser roles
  FOR i IN 1..4 LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub',(ARRAY[logi,sup,comm,outsider])[i],'role','authenticated')::text, true);
    SET LOCAL ROLE authenticated;
    SELECT count(*) INTO n_rdisp FROM public.order_manual_packaging_confirmations WHERE account_id=acc;
    RESET ROLE;
    PERFORM pg_temp.eq('rls',(ARRAY['logistics reads','supervisor reads','commercial reads nothing','other account reads nothing'])[i], n_rdisp::text, (ARRAY['2','2','0','0'])[i]);
  END LOOP;
END $qa$;

SELECT CASE WHEN got IS NOT DISTINCT FROM want THEN 'PASS' ELSE 'FAIL' END AS result, area, label, CASE WHEN got IS DISTINCT FROM want THEN 'got '||coalesce(got,'null')||', wanted '||want ELSE '' END AS detail FROM qa ORDER BY n;
DO $f$ DECLARE n int; BEGIN SELECT count(*) INTO n FROM qa WHERE got IS DISTINCT FROM want; IF n > 0 THEN RAISE EXCEPTION '% case(s) failed', n; END IF; END $f$;
ROLLBACK;
