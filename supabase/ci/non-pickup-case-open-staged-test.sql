-- F3-NR-02: verify that the case-opening RPC compiles and stays private.
-- This test is deliberately independent of production migrations and rolls back.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql
\i supabase/staged/non_pickup_case_open_DRAFT.sql
DO $$
DECLARE
  v_account UUID := gen_random_uuid();
  v_order UUID := gen_random_uuid();
  v_actor UUID := gen_random_uuid();
BEGIN
  IF to_regprocedure('public.open_non_pickup_case(uuid,uuid,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'non-pickup case-opening function missing';
  END IF;
  IF has_function_privilege('anon','public.open_non_pickup_case(uuid,uuid,uuid,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.open_non_pickup_case(uuid,uuid,uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'case opener accidentally exposed to browser';
  END IF;
  IF NOT has_function_privilege('service_role','public.open_non_pickup_case(uuid,uuid,uuid,text)','EXECUTE') THEN
    RAISE EXCEPTION 'case opener unavailable to server';
  END IF;
  BEGIN
    PERFORM public.open_non_pickup_case(v_account,v_actor,v_order,' ');
    RAISE EXCEPTION 'empty reason unexpectedly accepted';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL;
  END;
  BEGIN
    PERFORM public.open_non_pickup_case(v_account,v_actor,v_order,'QA synthetic');
    RAISE EXCEPTION 'nonmember unexpectedly allowed to open case';
  EXCEPTION WHEN SQLSTATE '42501' THEN NULL;
  END;
  IF EXISTS (SELECT 1 FROM public.non_pickup_cases)
     OR EXISTS (SELECT 1 FROM public.non_pickup_case_events) THEN
    RAISE EXCEPTION 'unauthorized request wrote a case';
  END IF;
END;
$$;
-- Synthetic positive path: no real accounts or data are used.
-- D+19 must not open; D+20 and D+30 open once; a picked-up D+30 cannot open.
DO $nr02open$
DECLARE
  v_user UUID := gen_random_uuid();
  v_account UUID;
  v_order UUID;
  v_contact UUID;
  v_conv UUID;
  v_days INTEGER;
  v_kind TEXT;
  v_arrival DATE;
  v_poll JSONB;
  v_result JSONB;
  v_repeat JSONB;
  v_case UUID;
BEGIN
  INSERT INTO auth.users(id,email) VALUES(v_user,'nr02-open-synthetic@example.invalid');
  SELECT account_id INTO v_account FROM public.profiles WHERE user_id=v_user;
  IF v_account IS NULL THEN RAISE EXCEPTION 'synthetic account absent'; END IF;
  UPDATE public.profiles
    SET account_role='agent',operational_role='logistics'
    WHERE user_id=v_user AND account_id=v_account;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
    VALUES(v_account,TRUE,TRUE)
    ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=TRUE;
  INSERT INTO public.order_shipment_settings(account_id,shalom_tracking_enabled)
    VALUES(v_account,TRUE)
    ON CONFLICT(account_id) DO UPDATE SET shalom_tracking_enabled=TRUE;
  INSERT INTO public.non_pickup_case_settings(account_id,enabled) VALUES(v_account,TRUE);
  FOR v_kind,v_days IN
    SELECT * FROM (VALUES ('not_due',19),('eligible',20),('abandoned',30),('picked',30)) AS items(kind,days)
  LOOP
    v_order := gen_random_uuid();
    v_contact := gen_random_uuid();
    v_conv := gen_random_uuid();
    v_arrival := (now() AT TIME ZONE 'America/Lima')::date - v_days;
    INSERT INTO public.contacts(id,user_id,account_id,phone,name)
      VALUES(v_contact,v_user,v_account,
        CASE v_kind WHEN 'not_due' THEN '51999888001' WHEN 'eligible' THEN '51999888002'
          WHEN 'abandoned' THEN '51999888003' ELSE '51999888004' END,
        'NR02 synthetic');
    INSERT INTO public.conversations(id,user_id,account_id,contact_id)
      VALUES(v_conv,v_user,v_account,v_contact);
    INSERT INTO public.order_confirmations
      (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
       seller_name,confirmed_by_name,request_key,delivery_status)
      VALUES(v_order,v_account,v_conv,'NR02 synthetic','900000001','Synthetic item',1,10,'Lima',
        'Synthetic seller','Synthetic seller','NR02-open-'||v_kind,'held');
    INSERT INTO public.order_shipments(order_id,account_id,tracking_number,tracking_code,created_by)
      VALUES(v_order,v_account,'12345678','AB12',v_user);
    v_poll := public.apply_shipment_poll(
      v_account,v_order,NULL,1,now() - interval '2 seconds',now() - interval '2 seconds',
      'cron','ok',200,10,'at_destination',
      jsonb_build_object('destino_fecha',v_arrival::text),
      'h',v_arrival::timestamp AT TIME ZONE 'UTC',NULL,FALSE,NULL,now()
    );
    IF v_poll->>'applied' IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'synthetic arrival failed: %',v_poll;
    END IF;
    IF v_kind = 'picked' THEN
      -- A confirmed collection supersedes the destination status: no new case.
      v_poll := public.apply_shipment_poll(
        v_account,v_order,NULL,1,now(),now(),'cron','ok',200,10,
        'delivered','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,now()
      );
      IF v_poll->>'applied' IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'synthetic pickup failed: %',v_poll;
      END IF;
    END IF;
    v_result := public.open_non_pickup_case(v_account,v_user,v_order,'Manual review in QA');
    IF v_kind IN ('not_due','picked') THEN
      IF v_result->>'reason' IS DISTINCT FROM 'not_eligible' THEN
        RAISE EXCEPTION 'Not-eligible case % unexpectedly opened: %',v_kind,v_result;
      END IF;
    ELSE
      IF v_result->>'created' IS DISTINCT FROM 'true' OR
         (v_result->>'row_version')::int <> 1 THEN
        RAISE EXCEPTION 'Eligible case % not opened: %',v_kind,v_result;
      END IF;
      v_case := (v_result->>'case_id')::uuid;
      v_repeat := public.open_non_pickup_case(v_account,v_user,v_order,'Repeated click');
      IF v_repeat->>'created' IS DISTINCT FROM 'false'
         OR (v_repeat->>'case_id')::uuid IS DISTINCT FROM v_case THEN
        RAISE EXCEPTION 'case opener was not idempotent: %',v_repeat;
      END IF;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.non_pickup_cases WHERE account_id=v_account)<>2
    OR (SELECT count(*) FROM public.non_pickup_case_events WHERE account_id=v_account)<>2 THEN
    RAISE EXCEPTION 'synthetic case/event counts are incorrect';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.non_pickup_case_events
    WHERE case_id=v_case AND action='opened' AND version=1
  ) THEN RAISE EXCEPTION 'no immutable opening event was recorded'; END IF;
  RAISE NOTICE 'F3_NR02_OPEN_SYNTHETIC_PASS';
END
$nr02open$;

ROLLBACK;
DO $$
BEGIN
  IF to_regprocedure('public.open_non_pickup_case(uuid,uuid,uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'case-opening function survived rollback';
  END IF;
END;
$$;
SELECT 'F3_NR02_OPEN_STAGED_PASS' AS result;
