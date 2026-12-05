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

-- Security regression: rejected calls must not create a history entry, mutate
-- a case, or accept a stale request key under different parameters/actors.
-- All examples use synthetic actors/accounts inside this disposable transaction.
DO $$
DECLARE
  v JSONB;
  event_count INTEGER;
  request_count INTEGER;
  current_version INTEGER;
  current_status TEXT;
BEGIN
  SELECT count(*) INTO event_count FROM public.non_pickup_case_events;
  SELECT count(*) INTO request_count FROM public.non_pickup_case_requests;
  SELECT row_version, management_status INTO current_version, current_status
    FROM public.non_pickup_cases WHERE id=pg_temp.ref('case');

  -- A duplicate request key must not be reinterpreted as a new operation.
  BEGIN
    PERFORM pg_temp.act('logi','offer_test_001',1,'refer');
    RAISE EXCEPTION 'request key accepted with a different action';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    PERFORM pg_temp.act('sup','offer_test_001',1,'mark_offered');
    RAISE EXCEPTION 'request key accepted with a different actor';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- A service-role call to a nonexisting case must not create one.
  BEGIN
    PERFORM public.apply_non_pickup_case_action(
      pg_temp.ref('account'),pg_temp.ref('logi'),gen_random_uuid(),
      'missingcase001',5,'refer','Caso inexistente',NULL
    );
    RAISE EXCEPTION 'nonexistent case transition was accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- An operator cannot impersonate another account's actor/case or use
  -- a switched-off account, even when the RPC is internally privileged.
  BEGIN
    PERFORM pg_temp.act('logi','wrongacct001',5,'refer','Caso ajeno','foreign_account');
    RAISE EXCEPTION 'cross-account actor accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM pg_temp.act('foreign','disabled001',5,'refer','Cuenta apagada','foreign_account');
    RAISE EXCEPTION 'disabled-account case accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- An invalid reason is rejected before any idempotency or business write.
  BEGIN
    PERFORM pg_temp.act('logi','blankreason001',5,'refer','  ');
    RAISE EXCEPTION 'empty reason accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;

  -- A case already reopened by the Supervisor cannot be reopened again.
  v:=pg_temp.act('sup','reopen_again001',5,'reopen');
  IF v->>'reason' IS DISTINCT FROM 'invalid_transition' THEN
    RAISE EXCEPTION 'reopen of an open case was not refused: %',v;
  END IF;

  IF (SELECT count(*) FROM public.non_pickup_case_events)<>event_count
     OR (SELECT count(*) FROM public.non_pickup_case_requests)<>request_count THEN
    RAISE EXCEPTION 'refused action changed events or idempotency ledger';
  END IF;
  IF (SELECT row_version FROM public.non_pickup_cases WHERE id=pg_temp.ref('case'))<>current_version
    OR (SELECT management_status FROM public.non_pickup_cases WHERE id=pg_temp.ref('case'))<>current_status THEN
    RAISE EXCEPTION 'refused action changed a case';
  END IF;
END $$;

ROLLBACK;
SELECT 'F3_NR02_ACTIONS_ROLLBACK_PASS' AS result;
