-- Session-local fixture shared by the cascade and concurrency checks. Disposable DB only, synthetic rows.
CREATE OR REPLACE FUNCTION pg_temp.vr_fixture(p_tag text, p_state text)
RETURNS TABLE(acc uuid, sup uuid, ord uuid, doc uuid, cand uuid, conv uuid) LANGUAGE plpgsql AS $$
DECLARE
  v_sup uuid := gen_random_uuid(); v_acc uuid; v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid();
  v_order uuid := gen_random_uuid(); v_doc uuid := gen_random_uuid(); v_cand uuid := gen_random_uuid(); v_out jsonb;
  v_number text := lpad((floor(random()*89999999)+10000000)::bigint::text, 8, '0');
BEGIN
  INSERT INTO auth.users(id,email) VALUES (v_sup, 'vr-'||p_tag||'-'||v_sup||'@example.invalid');
  SELECT p.account_id INTO v_acc FROM public.profiles p WHERE p.user_id=v_sup;
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id=v_sup;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled,multiproduct_enabled) VALUES(v_acc,true,true,true)
    ON CONFLICT(account_id) DO UPDATE SET confirm_enabled=true,logistics_mvp_enabled=true;
  INSERT INTO public.order_payment_settings(account_id,order_payments_enabled) VALUES(v_acc,true) ON CONFLICT(account_id) DO UPDATE SET order_payments_enabled=true;
  INSERT INTO public.order_shipment_settings(account_id,shalom_tracking_enabled) VALUES(v_acc,true) ON CONFLICT(account_id) DO UPDATE SET shalom_tracking_enabled=true;
  INSERT INTO public.order_logistics_settings(account_id,shalom_voucher_replacement_enabled,shalom_voucher_destination_change_enabled,voucher_customer_template_name,voucher_customer_template_language)
    VALUES(v_acc,true,true,'qa_voucher','es') ON CONFLICT(account_id) DO UPDATE SET shalom_voucher_replacement_enabled=true,
    shalom_voucher_destination_change_enabled=true,voucher_customer_template_name='qa_voucher',voucher_customer_template_language='es';
  INSERT INTO public.contacts(id,user_id,account_id,phone,name) VALUES(v_contact,v_sup,v_acc,'519'||v_number,'VR '||p_tag);
  INSERT INTO public.conversations(id,user_id,account_id,contact_id) VALUES(v_conv,v_sup,v_acc,v_contact);
  INSERT INTO public.order_confirmations(id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES(v_order,v_acc,v_conv,'synthetic','900000001','product',1,10,'Lima','seller','seller','vr-'||v_order,'held');
  v_out := public.register_order_document(v_acc,v_sup,v_doc,v_order,NULL,'k-'||v_doc,format('account-%s/orders/%s/vouchers/%s/v1.pdf',v_acc,v_order,v_doc),
    'v1.pdf','application/pdf',1000,encode(sha256(convert_to(v_doc::text,'UTF8')),'hex'),false);
  IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture upload %', v_out; END IF;
  v_out := public.review_order_document(v_acc,v_sup,v_doc,'validate',NULL,jsonb_build_object('dni','12345678','shalom_number',v_number,'shalom_code','FIX1'));
  IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture validate %', v_out; END IF;
  IF p_state <> 'plain' THEN
    v_out := public.stage_shalom_voucher_replacement(v_acc,v_sup,v_order,v_cand,'s-'||v_cand,'customer_change',
      format('account-%s/orders/%s/vouchers/%s/v2.pdf',v_acc,v_order,v_cand),'v2.pdf','application/pdf',1000,encode(sha256(convert_to(v_cand::text,'UTF8')),'hex'));
    IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture stage %', v_out; END IF;
    v_out := public.review_shalom_voucher_replacement(v_acc,v_sup,v_order,v_cand,reverse(v_number),'FIX2',CASE WHEN p_state IN ('reviewed','activated_same') THEN 'Lima' ELSE 'Piura' END,'12345678',1);
    IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture review %', v_out; END IF;
  END IF;
  IF p_state IN ('authorized','activated') THEN
    v_out := public.authorize_shalom_voucher_destination(v_acc,v_sup,v_order,v_cand,2,(SELECT version FROM public.order_logistics l WHERE l.order_id=v_order),
      (SELECT identifier_version FROM public.order_shipments s WHERE s.order_id=v_order),'cliente pidio otra agencia',true);
    IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture authorize %', v_out; END IF;
  END IF;
  IF p_state IN ('activated','activated_same') THEN
    v_out := public.activate_shalom_voucher_replacement(v_acc,v_sup,v_order,v_cand,2,(SELECT version FROM public.order_logistics l WHERE l.order_id=v_order),
      (SELECT identifier_version FROM public.order_shipments s WHERE s.order_id=v_order));
    IF v_out->>'ok' IS DISTINCT FROM 'true' THEN RAISE EXCEPTION 'fixture activate %', v_out; END IF;
  END IF;
  RETURN QUERY SELECT v_acc, v_sup, v_order, v_doc, v_cand, v_conv;
END $$;
