-- F3-03B additive draft-only schema test: disposable PostgreSQL, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/late_cancellation_review_notes_DRAFT.sql
\i supabase/staged/late_cancellation_review_note_rpc_DRAFT.sql
DO $$
DECLARE v_role TEXT; v_action TEXT;
BEGIN
  IF to_regclass('public.late_cancellation_review_notes') IS NULL THEN
    RAISE EXCEPTION 'F3-03B notes table not created';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.late_cancellation_review_notes'::regclass) THEN
    RAISE EXCEPTION 'F3-03B RLS disabled';
  END IF;
  IF EXISTS(SELECT 1 FROM pg_policies WHERE schemaname='public'
      AND tablename='late_cancellation_review_notes') THEN
    RAISE EXCEPTION 'F3-03B draft exposed a RLS policy';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public' AND c.relname='late_cancellation_review_note_summary'
      AND c.relkind='v' AND COALESCE(c.reloptions,'{}'::text[]) @> ARRAY['security_invoker=true']
  ) THEN RAISE EXCEPTION 'F3-03B summary must honor caller RLS'; END IF;
  FOREACH v_role IN ARRAY ARRAY['anon','authenticated','service_role'] LOOP
    IF has_table_privilege(v_role,'public.late_cancellation_review_note_summary','SELECT')
      THEN RAISE EXCEPTION 'F3-03B summary leaked to %',v_role; END IF;
    FOREACH v_action IN ARRAY ARRAY['SELECT','INSERT','UPDATE','DELETE'] LOOP
      IF has_table_privilege(v_role,'public.late_cancellation_review_notes',v_action) THEN
        RAISE EXCEPTION 'F3-03B unexpectedly grants % to %',v_action,v_role;
      END IF;
    END LOOP;
  END LOOP;
  IF has_function_privilege('anon',
      'public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)','EXECUTE')
    OR has_function_privilege('authenticated',
      'public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'F3-03B RPC exposed to browser';
  END IF;
  IF NOT has_function_privilege('service_role',
      'public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'F3-03B RPC unavailable to service_role';
  END IF;
  BEGIN
    PERFORM public.record_late_cancellation_review_note(gen_random_uuid(),gen_random_uuid(),
      gen_random_uuid(),'note_test_001','approve','Invalid business action');
    RAISE EXCEPTION 'F3-03B invalid kind was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM public.record_late_cancellation_review_note(gen_random_uuid(),gen_random_uuid(),
      gen_random_uuid(),'note_test_001','observation','unauthorized actor');
    RAISE EXCEPTION 'F3-03B unrecognized actor was accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM public.late_cancellation_review_notes) THEN
    RAISE EXCEPTION 'F3-03B unauthorized note created';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname='lc_review_note_request'
      AND contype='f' AND conrelid='public.late_cancellation_review_notes'::regclass
  ) THEN
    RAISE EXCEPTION 'F3-03B request and account FK absent';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger WHERE tgrelid='public.late_cancellation_review_notes'::regclass
      AND tgname='lc_review_note_immutable' AND NOT tgisinternal
  ) THEN RAISE EXCEPTION 'F3-03B immutable trigger absent'; END IF;
END;
$$;
-- Positive synthetic request + note; this whole transaction is rolled back.
DO $f303b$
DECLARE
  v_user UUID := gen_random_uuid();
  v_foreign UUID := gen_random_uuid();
  v_account UUID;
  v_foreign_account UUID;
  v_order UUID := gen_random_uuid();
  v_contact UUID := gen_random_uuid();
  v_conversation UUID := gen_random_uuid();
  v_doc UUID := gen_random_uuid();
  v_request JSONB;
  v_note JSONB;
  v_replay JSONB;
  v_followup JSONB;
  v_note_created_at TIMESTAMPTZ;
  v_followup_created_at TIMESTAMPTZ;
  v_request_id UUID;
  v_business_before TEXT;
  v_business_after TEXT;
BEGIN
  INSERT INTO auth.users(id,email) VALUES
    (v_user,'f303b-logi@example.invalid'),
    (v_foreign,'f303b-foreign@example.invalid');
  SELECT account_id INTO v_account FROM public.profiles WHERE user_id=v_user;
  SELECT account_id INTO v_foreign_account FROM public.profiles WHERE user_id=v_foreign;
  IF v_account IS NULL OR v_foreign_account IS NULL OR v_account=v_foreign_account THEN
    RAISE EXCEPTION 'F3-03B synthetic account fixtures missing';
  END IF;
  UPDATE public.profiles SET account_role='agent',operational_role='logistics'
    WHERE user_id=v_user AND account_id=v_account;
  UPDATE public.profiles SET operational_role='supervisor'
    WHERE user_id=v_foreign AND account_id=v_foreign_account;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
    VALUES (v_account,TRUE,TRUE),(v_foreign_account,TRUE,TRUE)
    ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=TRUE;
  INSERT INTO public.logistics_incident_settings(account_id,enabled) VALUES(v_account,TRUE);
  INSERT INTO public.late_cancellation_settings(account_id,requests_enabled) VALUES(v_account,TRUE);
  INSERT INTO public.contacts(id,user_id,account_id,phone,name)
    VALUES(v_contact,v_user,v_account,'51901777001','F303B synthetic');
  INSERT INTO public.conversations(id,user_id,account_id,contact_id)
    VALUES(v_conversation,v_user,v_account,v_contact);
  INSERT INTO public.order_confirmations
    (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
     seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES(v_order,v_account,v_conversation,'F303B synthetic','900000001','Synthetic item',1,10,
           'Lima','Synthetic seller','Synthetic seller','F303B-review','held');
  INSERT INTO public.order_documents
    (id,account_id,order_id,kind,status,association,request_key,storage_path,
     original_filename,mime_type,size_bytes,content_hash,source,uploaded_by)
    VALUES(v_doc,v_account,v_order,'voucher','pending_review','direct','F303B-voucher',
      'account-'||v_account||'/orders/x/vouchers/'||v_doc||'/v.pdf',
      'v.pdf','application/pdf',10,
      encode(sha256(convert_to('F303B-voucher','UTF8')),'hex'),'upload',v_user);
  SELECT public.request_late_cancellation(v_account,v_user,'F303B-request-01',v_order,
    'Synthetic customer requested cancellation') INTO v_request;
  IF v_request->>'created' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'F3-03B request fixture failed: %',v_request;
  END IF;
  v_request_id := (v_request->>'request_id')::uuid;
  SELECT md5(row_to_json(o)::text) INTO v_business_before
    FROM public.order_confirmations o WHERE o.id=v_order;
  SELECT public.record_late_cancellation_review_note(
    v_account,v_user,v_request_id,'F303B-note-01','observation','Waiting for physical evidence'
  ) INTO v_note;
  IF v_note->>'created' IS DISTINCT FROM 'true' OR v_note->>'replayed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'F3-03B initial note failed: %',v_note;
  END IF;
  SELECT public.record_late_cancellation_review_note(
    v_account,v_user,v_request_id,'F303B-note-01','observation','Waiting for physical evidence'
  ) INTO v_replay;
  IF v_replay->>'created' IS DISTINCT FROM 'false'
    OR v_replay->>'replayed' IS DISTINCT FROM 'true'
    OR v_replay->>'note_id' IS DISTINCT FROM v_note->>'note_id' THEN
    RAISE EXCEPTION 'F3-03B note idempotency failed: %',v_replay;
  END IF;
  BEGIN
    PERFORM public.record_late_cancellation_review_note(
      v_account,v_user,v_request_id,'F303B-note-01','observation','Changed evidence'
    );
    RAISE EXCEPTION 'F3-03B conflicting note key unexpectedly accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.record_late_cancellation_review_note(
      v_account,v_foreign,v_request_id,'F303B-note-02','observation','Cross-account access'
    );
    RAISE EXCEPTION 'F3-03B foreign actor unexpectedly accepted';
  EXCEPTION WHEN SQLSTATE '42501' THEN NULL;
  END;
  IF (SELECT count(*) FROM public.late_cancellation_review_notes
       WHERE account_id=v_account AND request_id=v_request_id) <> 1 THEN
    RAISE EXCEPTION 'F3-03B duplicate or unauthorized note recorded';
  END IF;
  IF (SELECT observation_count FROM public.late_cancellation_review_note_summary
      WHERE account_id=v_account AND request_id=v_request_id) IS DISTINCT FROM 1
    OR (SELECT last_observation_at FROM public.late_cancellation_review_note_summary
      WHERE account_id=v_account AND request_id=v_request_id) IS NULL THEN
    RAISE EXCEPTION 'F3-03B summary failed to show one immutable observation';
  END IF;
  IF EXISTS(SELECT 1 FROM public.late_cancellation_review_note_summary
    WHERE account_id=v_foreign_account AND request_id=v_request_id) THEN
    RAISE EXCEPTION 'F3-03B summary incorrectly matched a foreign account';
  END IF;
  -- One follow-up is a second historical observation, not an approval.
  -- Independent keys append, a replay must not increment the summary.
  SELECT created_at INTO v_note_created_at FROM public.late_cancellation_review_notes
    WHERE id=(v_note->>'note_id')::uuid;
  SELECT public.record_late_cancellation_review_note(
    v_account,v_user,v_request_id,'F303B-note-03','physical_followup','Pending receipt at warehouse'
  ) INTO v_followup;
  IF v_followup->>'created' IS DISTINCT FROM 'true'
    OR v_followup->>'replayed' IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'F3-03B legitimate follow-up not appended: %',v_followup;
  END IF;
  SELECT created_at INTO v_followup_created_at FROM public.late_cancellation_review_notes
    WHERE id=(v_followup->>'note_id')::uuid;
  SELECT public.record_late_cancellation_review_note(
    v_account,v_user,v_request_id,'F303B-note-03','physical_followup','Pending receipt at warehouse'
  ) INTO v_replay;
  IF v_replay->>'replayed' IS DISTINCT FROM 'true'
    OR v_replay->>'note_id' IS DISTINCT FROM v_followup->>'note_id' THEN
    RAISE EXCEPTION 'F3-03B follow-up replay is not idempotent: %',v_replay;
  END IF;
  IF (SELECT observation_count FROM public.late_cancellation_review_note_summary
      WHERE account_id=v_account AND request_id=v_request_id) IS DISTINCT FROM 2
    OR (SELECT last_observation_at FROM public.late_cancellation_review_note_summary
      WHERE account_id=v_account AND request_id=v_request_id)
      IS DISTINCT FROM GREATEST(v_note_created_at,v_followup_created_at)
    OR (SELECT count(*) FROM public.late_cancellation_review_notes
      WHERE account_id=v_account AND request_id=v_request_id) <> 2 THEN
    RAISE EXCEPTION 'F3-03B second observation/replay changed history summary';
  END IF;
  BEGIN
    UPDATE public.late_cancellation_review_notes SET note='Changed without review'
      WHERE id=(v_followup->>'note_id')::uuid;
    RAISE EXCEPTION 'F3-03B immutable follow-up unexpectedly updated';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    DELETE FROM public.late_cancellation_review_notes
      WHERE id=(v_followup->>'note_id')::uuid;
    RAISE EXCEPTION 'F3-03B immutable follow-up unexpectedly deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  SELECT md5(row_to_json(o)::text) INTO v_business_after
    FROM public.order_confirmations o WHERE o.id=v_order;
  IF v_business_before IS DISTINCT FROM v_business_after
    OR EXISTS(SELECT 1 FROM public.order_cancellations WHERE account_id=v_account AND order_id=v_order)
    OR EXISTS(SELECT 1 FROM public.order_payments WHERE account_id=v_account AND order_id=v_order) THEN
    RAISE EXCEPTION 'F3-03B note changed order, cancellation or payment';
  END IF;
  RAISE NOTICE 'F3_03B_SYNTHETIC_NOTE_IDEMPOTENCY_AND_ISOLATION_PASS';
END
$f303b$;

ROLLBACK;
DO $$
BEGIN
  IF to_regprocedure('public.record_late_cancellation_review_note(uuid,uuid,uuid,text,text,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-03B RPC survived rollback';
  END IF;
  IF to_regclass('public.late_cancellation_review_note_summary') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-03B summary survived rollback';
  END IF;
  IF to_regclass('public.late_cancellation_review_notes') IS NOT NULL THEN
    RAISE EXCEPTION 'F3-03B notes survived rollback';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_indexes WHERE schemaname='public'
     AND indexname='late_cancellation_requests_id_account_review_draft') THEN
    RAISE EXCEPTION 'F3-03B draft index survived rollback';
  END IF;
END;
$$;
SELECT 'F3_03B_STAGED_REVIEW_NOTES_ROLLBACK_PASS' AS result;
