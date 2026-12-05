-- Schema and actions run together, then ROLLBACK on disposable PostgreSQL.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql
\i supabase/staged/non_pickup_case_actions_DRAFT.sql

CREATE TEMP TABLE qa_ids (key TEXT PRIMARY KEY, id UUID NOT NULL);
DO $$
DECLARE k TEXT; v UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['logi','sup','foreign'] LOOP
    v := gen_random_uuid();
    INSERT INTO auth.users(id,email) VALUES(v,'nr02-'||k||'@example.invalid');
    INSERT INTO qa_ids VALUES(k,v);
  END LOOP;
  INSERT INTO qa_ids SELECT 'account',account_id FROM public.profiles WHERE user_id=(SELECT id FROM qa_ids WHERE key='sup');
  INSERT INTO qa_ids SELECT 'foreign_account',account_id FROM public.profiles WHERE user_id=(SELECT id FROM qa_ids WHERE key='foreign');
  UPDATE public.profiles SET account_id=(SELECT id FROM qa_ids WHERE key='account'),account_role='agent'
    WHERE user_id=(SELECT id FROM qa_ids WHERE key='logi');
  UPDATE public.profiles SET operational_role='logistics' WHERE user_id=(SELECT id FROM qa_ids WHERE key='logi');
  UPDATE public.profiles SET operational_role='supervisor' WHERE user_id IN (
    (SELECT id FROM qa_ids WHERE key='sup'),(SELECT id FROM qa_ids WHERE key='foreign')
  );
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
  SELECT id,TRUE,TRUE FROM qa_ids WHERE key IN ('account','foreign_account')
  ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=TRUE;
  INSERT INTO public.non_pickup_case_settings(account_id,enabled)
    SELECT id,TRUE FROM qa_ids WHERE key='account';
  INSERT INTO public.non_pickup_case_settings(account_id,enabled)
    SELECT id,FALSE FROM qa_ids WHERE key='foreign_account';
  INSERT INTO public.non_pickup_cases
    (account_id,order_id,identifier_version,destination_episode,arrival_date,arrival_basis,management_status)
  VALUES
    ((SELECT id FROM qa_ids WHERE key='account'),gen_random_uuid(),1,1,'2026-07-02','calendar_date','in_review')
  RETURNING id INTO v;
  INSERT INTO qa_ids VALUES ('case',v);
END $$;
CREATE OR REPLACE FUNCTION pg_temp.ref(k TEXT) RETURNS UUID LANGUAGE sql AS $$
 SELECT id FROM qa_ids WHERE key=k $$;
CREATE OR REPLACE FUNCTION pg_temp.act(
  actor TEXT, key TEXT, vers INTEGER, operation TEXT, explanation TEXT DEFAULT 'Motivo confirmado',
  ac TEXT DEFAULT 'account'
) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE v JSONB;
BEGIN
  SELECT public.apply_non_pickup_case_action(pg_temp.ref(ac),pg_temp.ref(actor),pg_temp.ref('case'),
    key,vers,operation,explanation,NULL) INTO v;
  RETURN v;
END $$;

DO $$
DECLARE v JSONB; before_count INTEGER;
BEGIN
  -- service role is the only caller; browser role must not invoke.
  IF has_function_privilege('authenticated',
    'public.apply_non_pickup_case_action(uuid,uuid,uuid,text,integer,text,text,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'browser can call action RPC';
  END IF;
  SELECT count(*) INTO before_count FROM public.non_pickup_case_events;
  v:=pg_temp.act('logi','offer_test_001',1,'mark_offered');
  IF v->>'status'<>'offered' OR (v->>'row_version')::int<>2 THEN
    RAISE EXCEPTION 'offer transition failed: %',v;
  END IF;
  IF (SELECT count(*) FROM public.non_pickup_case_events)<>before_count+1 THEN
    RAISE EXCEPTION 'one event missing';
  END IF;
  v:=pg_temp.act('logi','offer_test_001',1,'mark_offered');
  IF v->>'replayed'<>'true' OR (SELECT count(*) FROM public.non_pickup_case_events)<>before_count+1 THEN
    RAISE EXCEPTION 'idempotent replay changed history: %',v;
  END IF;
  v:=pg_temp.act('logi','stale_test_001',1,'refer');
  IF v->>'reason'<>'stale_version' THEN RAISE EXCEPTION 'stale version not rejected'; END IF;
  v:=pg_temp.act('logi','refer_test_001',2,'refer');
  IF v->>'status'<>'referred' THEN RAISE EXCEPTION 'derivation missing: %',v; END IF;
  v:=pg_temp.act('logi','resolve_test_001',3,'resolve');
  IF v->>'status'<>'resolved' THEN RAISE EXCEPTION 'resolution missing: %',v; END IF;
  v:=pg_temp.act('logi','reopen_test_001',4,'reopen');
  IF v->>'reason'<>'supervisor_required' THEN RAISE EXCEPTION 'logistics reopened supervisor-only case'; END IF;
  v:=pg_temp.act('sup','reopen_test_002',4,'reopen');
  IF v->>'status'<>'in_review' THEN RAISE EXCEPTION 'supervisor reopening failed: %',v; END IF;
  BEGIN
    v:=pg_temp.act('foreign','foreign_test_001',5,'mark_offered');
    RAISE EXCEPTION 'foreign operator was accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    v:=pg_temp.act('logi','fraud_test_001',5,'confirm_return');
    RAISE EXCEPTION 'unverified physical return accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  IF (SELECT count(*) FROM public.non_pickup_case_events)<>before_count+4 THEN
    RAISE EXCEPTION 'unexpected events after refused operations';
  END IF;
END $$;
ROLLBACK;
SELECT 'F3_NR02_ACTIONS_ROLLBACK_PASS' AS result;
