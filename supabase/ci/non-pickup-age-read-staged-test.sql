-- F3-NR-04: execute STAGED Shalom age listing only in disposable PostgreSQL.
-- No arrivals/pickup/financial/message data mutated. No runnable migration.
\set ON_ERROR_STOP on
BEGIN;
\i supabase/staged/non_pickup_case_management_DRAFT.sql
\i supabase/staged/20261223000000_non_pickup_age_read.sql
DO $$
DECLARE
  v_account UUID := gen_random_uuid();
  v_count INTEGER;
BEGIN
  IF to_regprocedure('public.list_non_pickup_age_candidates(uuid,text,uuid,integer)') IS NULL THEN
    RAISE EXCEPTION 'age listing function missing';
  END IF;
  IF has_function_privilege('anon',
      'public.list_non_pickup_age_candidates(uuid,text,uuid,integer)','EXECUTE')
    OR has_function_privilege('authenticated',
      'public.list_non_pickup_age_candidates(uuid,text,uuid,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'age listing exposed to browser';
  END IF;
  IF NOT has_function_privilege('service_role',
      'public.list_non_pickup_age_candidates(uuid,text,uuid,integer)','EXECUTE') THEN
    RAISE EXCEPTION 'service role cannot read age candidates';
  END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned age data'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'review_offer',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned offers'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'abandonment_review',NULL,50);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned abandonment'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'requires_review',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown account returned review data'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'unexpected_filter',NULL,25);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unknown filter returned data'; END IF;
  SELECT count(*) INTO v_count FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,51);
  IF v_count <> 0 THEN RAISE EXCEPTION 'unbounded request returned data'; END IF;
END; $$;

-- Real evaluator integration using five completely synthetic shipments.
-- Ages are relative to the Lima calendar day, not UTC: D+19 / +20 / +29 / +30.
-- D+30 picked-up order is excluded from active offer/abandonment filters.
CREATE TEMP TABLE nr04_synthetic_cases(kind TEXT PRIMARY KEY, order_id UUID NOT NULL);
DO $nr04$
DECLARE
  v_user UUID := gen_random_uuid();
  v_account UUID;
  v_order UUID;
  v_contact UUID;
  v_conv UUID;
  v_arrival DATE;
  v_result JSONB;
  v_kind TEXT;
  v_days INTEGER;
  v_today DATE := (now() AT TIME ZONE 'America/Lima')::date;
  v_active INTEGER;
  v_offer INTEGER;
  v_abandoned INTEGER;
  v_excluded INTEGER;
  v_resolved INTEGER;
BEGIN
  INSERT INTO auth.users(id,email) VALUES(v_user,'nr04-age-synthetic@example.invalid');
  SELECT account_id INTO v_account FROM public.profiles WHERE user_id=v_user;
  IF v_account IS NULL THEN RAISE EXCEPTION 'NR04 fixture account was not created'; END IF;
  INSERT INTO public.order_integration_settings(account_id,confirm_enabled,logistics_mvp_enabled)
  VALUES(v_account,TRUE,TRUE)
  ON CONFLICT(account_id) DO UPDATE SET logistics_mvp_enabled=TRUE;
  INSERT INTO public.order_shipment_settings(account_id,shalom_tracking_enabled)
  VALUES(v_account,TRUE)
  ON CONFLICT(account_id) DO UPDATE SET shalom_tracking_enabled=TRUE;

  FOR v_kind,v_days IN
    SELECT * FROM (VALUES ('d19',19),('d20',20),('d29',29),('d30',30),('picked',30)) AS days(kind,age)
  LOOP
    v_order := gen_random_uuid();
    v_contact := gen_random_uuid();
    v_conv := gen_random_uuid();
    v_arrival := v_today - v_days;
    -- Match the established Shalom integration test's synthetic relationships.
    INSERT INTO public.contacts(id,user_id,account_id,phone,name)
    VALUES(v_contact,v_user,v_account,
      '5199900000' || CASE v_kind
        WHEN 'd19' THEN '1' WHEN 'd20' THEN '2' WHEN 'd29' THEN '3'
        WHEN 'd30' THEN '4' WHEN 'picked' THEN '5' END,
      'NR04 synthetic');
    INSERT INTO public.conversations(id,user_id,account_id,contact_id)
    VALUES(v_conv,v_user,v_account,v_contact);
    INSERT INTO public.order_confirmations
      (id,account_id,conversation_id,customer_name,phone,product,quantity,price,destination,
       seller_name,confirmed_by_name,request_key,delivery_status)
    VALUES(v_order,v_account,v_conv,'Synthetic NR04','900000000','Synthetic item',1,10,'Lima',
       'Synthetic seller','Synthetic seller','NR04-'||v_kind,'held');
    INSERT INTO public.order_shipments(order_id,account_id,tracking_number,tracking_code,created_by)
    VALUES(v_order,v_account,'12345678','AB12',v_user);
    INSERT INTO nr04_synthetic_cases VALUES(v_kind,v_order);
    -- The Shalom source timestamp is a trusted date-only field. The poll
    -- itself is current so last_success_at is fresher than the D+16 gate.
    v_result := public.apply_shipment_poll(
      v_account,v_order,NULL,1,now() - interval '2 seconds',now() - interval '2 seconds','cron','ok',200,10,
      'at_destination',jsonb_build_object('destino_fecha',v_arrival::text),
      'h',v_arrival::timestamp AT TIME ZONE 'UTC',NULL,FALSE,NULL,now()
    );
    IF v_result->>'applied' IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'NR04 fixture arrival for % failed: %',v_kind,v_result;
    END IF;
    IF v_kind = 'picked' THEN
      v_result := public.apply_shipment_poll(
        v_account,v_order,NULL,1,now(),now(),'cron','ok',200,10,
        'delivered','{}'::jsonb,'h',NULL,NULL,FALSE,NULL,now()
      );
      IF v_result->>'applied' IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'NR04 fixture picked-up state failed: %',v_result;
      END IF;
    END IF;
  END LOOP;

  -- Current-episode D+30 resolved, D+20 offered but still active.
  INSERT INTO public.non_pickup_cases
    (account_id,order_id,identifier_version,destination_episode,arrival_date,arrival_basis,management_status,resolved_at)
  SELECT v_account,e.order_id,e.identifier_version,e.destination_episode,e.arrival_date,e.date_basis,
    'resolved',clock_timestamp()
  FROM public.shalom_no_pickup_evaluate(v_account,16,now()) e
  JOIN nr04_synthetic_cases x ON x.order_id=e.order_id AND x.kind='d30';
  INSERT INTO public.non_pickup_cases
    (account_id,order_id,identifier_version,destination_episode,arrival_date,arrival_basis,management_status)
  SELECT v_account,e.order_id,e.identifier_version,e.destination_episode,e.arrival_date,e.date_basis,'offered'
  FROM public.shalom_no_pickup_evaluate(v_account,16,now()) e
  JOIN nr04_synthetic_cases x ON x.order_id=e.order_id AND x.kind='d20';
  SELECT count(*) INTO v_active FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,25);
  SELECT count(*) INTO v_offer FROM public.list_non_pickup_age_candidates(v_account,'review_offer',NULL,25);
  SELECT count(*) INTO v_abandoned FROM public.list_non_pickup_age_candidates(v_account,'abandonment_review',NULL,25);
  SELECT count(*) INTO v_excluded FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,1);
  SELECT count(*) INTO v_resolved FROM public.list_non_pickup_age_candidates(v_account,'resolved',NULL,25);
  -- The SQL contract returns p_limit + 1 rows to signal another page;
  -- a request for 1 item must fetch 2 when another item exists.
  IF v_active<>2 OR v_offer<>2 OR v_abandoned<>0 OR v_excluded<>2 OR v_resolved<>1 THEN
    RAISE EXCEPTION 'NR04 age filters mismatch active=% offer=% abandonment=% first-page=% resolved=%',
      v_active,v_offer,v_abandoned,v_excluded,v_resolved;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.list_non_pickup_age_candidates(v_account,'active',NULL,25) a
    JOIN nr04_synthetic_cases k ON k.order_id=a.order_id
    WHERE k.kind IN ('d19','picked','d30')
  ) THEN RAISE EXCEPTION 'NR04 included not-due or picked-up shipment'; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.list_non_pickup_age_candidates(v_account,'resolved',NULL,25) a
    JOIN nr04_synthetic_cases k ON k.order_id=a.order_id
    WHERE k.kind='d30' AND a.days_since_arrival=30 AND a.management_status='resolved'
  ) THEN RAISE EXCEPTION 'NR04 resolved history missing'; END IF;
  RAISE NOTICE 'F3_NR04_AGE_BOUNDARY_SYNTHETIC_PASS';
END;
$nr04$;

ROLLBACK;
DO $$
BEGIN
  IF to_regprocedure('public.list_non_pickup_age_candidates(uuid,text,uuid,integer)') IS NOT NULL THEN
    RAISE EXCEPTION 'staged age listing remained after rollback';
  END IF;
END; $$;
SELECT 'F3_NR04_STAGED_AGE_SQL_PASS' AS result;
