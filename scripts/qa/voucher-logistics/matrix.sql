-- Permission matrix of the replacement STAGE call: order shape x role. Disposable DB only; everything is rolled back.
\set QUIET on
BEGIN;
CREATE TEMP TABLE qa_matrix(shape text, role text, outcome text);
DO $$
DECLARE
  v_owner uuid := gen_random_uuid(); v_acc uuid; r record; s text; u uuid; v_out jsonb; v_outcome text;
  v_order uuid; v_doc uuid; v_contact uuid; v_conv uuid; v_cand uuid; v_n int := 0;
  users jsonb := '{}';
BEGIN
  INSERT INTO auth.users(id,email) VALUES (v_owner,'qa-mx-owner-'||v_owner||'@example.invalid');
  SELECT account_id INTO v_acc FROM public.profiles WHERE user_id=v_owner;
  FOR r IN SELECT * FROM (VALUES ('logistics','agent','logistics'),('supervisor','agent','supervisor'),('commercial','agent','commercial'),('viewer','viewer','logistics')) x(name,acc_role,op) LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users(id,email) VALUES (u,'qa-mx-'||r.name||'-'||u||'@example.invalid');
    -- two statements, as in the app: joining an account clears the operational role
    UPDATE public.profiles SET account_id=v_acc, account_role=r.acc_role::public.account_role_enum WHERE user_id=u;
    UPDATE public.profiles SET operational_role=r.op::public.operational_role_enum WHERE user_id=u;
    users := users || jsonb_build_object(r.name, u);
  END LOOP;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled) VALUES(v_acc,true,true,true)
    ON CONFLICT(account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true;
  INSERT INTO public.order_logistics_settings(account_id,shalom_voucher_replacement_enabled) VALUES(v_acc,true)
    ON CONFLICT(account_id) DO UPDATE SET shalom_voucher_replacement_enabled=true;
  FOREACH s IN ARRAY ARRAY['voucher_validated','packing_standard','ready_standard','ready_voucher_direct'] LOOP
    v_n := v_n+1; v_order := gen_random_uuid(); v_doc := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    INSERT INTO public.contacts(id,user_id,account_id,phone,name) VALUES(v_contact,v_owner,v_acc,'5199100000'||v_n,'MX');
    INSERT INTO public.conversations(id,user_id,account_id,contact_id) VALUES(v_conv,v_owner,v_acc,v_contact);
    INSERT INTO public.conversation_routing(conversation_id,account_id,stage,version) VALUES(v_conv,v_acc,'logistics',1);
    INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
      VALUES(v_order,v_acc,v_conv,'synthetic','900000001','product',1,10,'Lima','seller','seller','mx-'||v_order,'held');
    v_out := public.register_order_document(v_acc,(users->>'logistics')::uuid,v_doc,v_order,NULL,'mx-'||v_doc,
      format('account-%s/orders/%s/vouchers/%s/v1.pdf',v_acc,v_order,v_doc),'v1.pdf','application/pdf',1000,encode(sha256(convert_to(v_doc::text,'UTF8')),'hex'),false);
    IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'upload %',v_out; END IF;
    v_out := public.review_order_document(v_acc,(users->>'logistics')::uuid,v_doc,'validate',NULL,jsonb_build_object('dni','12345678','shalom_number','5550000'||v_n,'shalom_code','MXQA'));
    IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'validate %',v_out; END IF;
    -- shape only: the fixture sets the state directly, triggers off for this statement
    SET LOCAL session_replication_role = replica;
    IF s='packing_standard' THEN
      UPDATE public.order_logistics SET status='packing', packaging_mode='standard', packaging_started_at=now(), packaging_started_by=v_owner WHERE order_id=v_order;
    ELSIF s='ready_standard' THEN
      UPDATE public.order_logistics SET status='ready_for_dispatch', packaging_mode='standard', evidence_document_id=gen_random_uuid(),
        packaging_started_at=now(), packaging_started_by=v_owner, packaging_completed_at=now(), packaging_completed_by=v_owner, completed_dispatch_id=gen_random_uuid() WHERE order_id=v_order;
    ELSIF s='ready_voucher_direct' THEN
      UPDATE public.order_logistics SET status='ready_for_dispatch', packaging_mode='voucher_direct', ready_via_voucher_dispatch_id=gen_random_uuid() WHERE order_id=v_order;
    END IF;
    SET LOCAL session_replication_role = origin;
    FOR r IN SELECT key AS name, value AS id FROM jsonb_each_text(users) LOOP
      BEGIN
        v_cand := gen_random_uuid();
        v_out := public.stage_shalom_voucher_replacement(v_acc,r.id::uuid,v_order,v_cand,'mx-'||v_cand,'other',
          format('account-%s/orders/%s/vouchers/%s/v2.pdf',v_acc,v_order,v_cand),'v2.pdf','application/pdf',1000,encode(sha256(convert_to(v_cand::text,'UTF8')),'hex'));
        v_outcome := CASE WHEN v_out->>'ok'='true' THEN 'allowed' ELSE v_out->>'reason' END;
        RAISE EXCEPTION 'qa_undo';
      EXCEPTION WHEN OTHERS THEN
        IF SQLERRM <> 'qa_undo' THEN v_outcome := SQLERRM; END IF;
      END;
      INSERT INTO qa_matrix VALUES (s, r.name, v_outcome);
    END LOOP;
  END LOOP;
END $$;
\pset format unaligned
\pset tuples_only on
SELECT shape||'|'||role||'|'||outcome FROM qa_matrix ORDER BY shape, role;
ROLLBACK;
