-- F3-02 non-pickup tracking, end to end on the real migration. Synthetic data, disposable database, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE nr_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);
CREATE FUNCTION pg_temp.id(name TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT v FROM nr_ids WHERE k = name $$;
CREATE FUNCTION pg_temp.expect(ok BOOLEAN, label TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'NR check failed: %', label; END IF;
END $$;

-- Accounts and people: two logistics operators and a supervisor share account A; a viewer, a commercial and a supervisor of account B do not.
DO $$
DECLARE k TEXT; u UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['sup', 'logi', 'logi2', 'viewer', 'commercial', 'foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'nr-' || k || '@example.invalid');
    INSERT INTO nr_ids VALUES (k, u);
  END LOOP;
  INSERT INTO nr_ids SELECT 'acc', account_id FROM public.profiles WHERE user_id = pg_temp.id('sup');
  INSERT INTO nr_ids SELECT 'other', account_id FROM public.profiles WHERE user_id = pg_temp.id('foreign');
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'agent'
   WHERE user_id IN (pg_temp.id('logi'), pg_temp.id('logi2'), pg_temp.id('commercial'));
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'viewer' WHERE user_id = pg_temp.id('viewer');
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id IN (pg_temp.id('logi'), pg_temp.id('logi2'), pg_temp.id('viewer'));
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.id('sup'), pg_temp.id('foreign'));
  UPDATE public.profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.id('commercial');
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM nr_ids WHERE nr_ids.k IN ('acc', 'other')
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (pg_temp.id('acc'), TRUE)
    ON CONFLICT (account_id) DO UPDATE SET shalom_tracking_enabled = TRUE;
END $$;

-- Synthetic Shalom shipments by age in Lima days. 'picked' reached D+30 and was then collected.
DO $$
DECLARE
  v_kind TEXT; v_days INTEGER; v_order UUID; v_contact UUID; v_conv UUID; v_arrival DATE; v_poll JSONB; n INTEGER := 0;
BEGIN
  FOR v_kind, v_days IN
    SELECT * FROM (VALUES ('d19', 19), ('d20', 20), ('d29', 29), ('d30', 30), ('picked', 30)) AS t(kind, age)
  LOOP
    n := n + 1;
    v_order := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    v_arrival := (now() AT TIME ZONE 'America/Lima')::date - v_days;
    INSERT INTO public.contacts (id, user_id, account_id, phone, name)
      VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '5199977000' || n, 'NR synthetic');
    INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
    INSERT INTO public.order_confirmations
      (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente ' || v_kind, '900000000', 'Producto sintetico', 1, 10, 'Agencia ' || v_kind,
              'Vendedor', 'Vendedor', 'NR-' || v_kind, 'held');
    INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by)
      VALUES (v_order, pg_temp.id('acc'), '1234567' || n, 'AB12', pg_temp.id('sup'));
    v_poll := public.apply_shipment_poll(
      pg_temp.id('acc'), v_order, NULL, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10,
      'at_destination',
      -- d20 and d29 arrive in the form Shalom really sends (local date and time, read as Peru time); the others as a bare date
      jsonb_build_object('destino_fecha', CASE WHEN v_kind IN ('d20', 'd29') THEN v_arrival::text || ' 09:00:09' ELSE v_arrival::text END), 'h',
      CASE WHEN v_kind IN ('d20', 'd29') THEN (v_arrival::text || ' 09:00:09')::timestamp AT TIME ZONE 'America/Lima' ELSE v_arrival::timestamp AT TIME ZONE 'UTC' END,
      NULL, FALSE, NULL, now());
    PERFORM pg_temp.expect(v_poll ->> 'applied' = 'true', 'arrival ' || v_kind);
    IF v_kind = 'picked' THEN
      v_poll := public.apply_shipment_poll(pg_temp.id('acc'), v_order, NULL, 1, now(), now(), 'cron', 'ok', 200, 10,
        'delivered', '{}'::jsonb, 'h', NULL, NULL, FALSE, NULL, now());
      PERFORM pg_temp.expect(v_poll ->> 'applied' = 'true', 'pickup');
    END IF;
    INSERT INTO nr_ids VALUES (v_kind, v_order);
  END LOOP;
END $$;

-- Fingerprint of everything this module must never change.
CREATE TEMP TABLE nr_before AS
SELECT (SELECT md5(COALESCE(string_agg(t::text, '' ORDER BY t::text), '')) FROM public.order_confirmations t) AS orders,
       (SELECT md5(COALESCE(string_agg(t::text, '' ORDER BY t::text), '')) FROM public.order_shipments t) AS shipments,
       (SELECT md5(COALESCE(string_agg(t::text, '' ORDER BY t::text), '')) FROM public.order_shipment_events t) AS shipment_events,
       (SELECT count(*) FROM public.order_shipment_alerts) AS alerts,
       (SELECT count(*) FROM public.messages) AS messages,
       (SELECT count(*) FROM public.notifications) AS notifications,
       (SELECT count(*) FROM public.logistics_incidents) AS incidents;

CREATE FUNCTION pg_temp.list(f TEXT, actor TEXT DEFAULT 'logi', status TEXT DEFAULT NULL, assignee UUID DEFAULT NULL,
                             search TEXT DEFAULT NULL, lim INTEGER DEFAULT 50, after UUID DEFAULT NULL)
RETURNS SETOF TEXT LANGUAGE sql AS $$
  SELECT k.k FROM public.list_non_pickup_tracking(pg_temp.id('acc'), pg_temp.id(actor), f, status, assignee, NULL, search, NULL, NULL, after, lim) r
   JOIN nr_ids k ON k.v = r.order_id
$$;
CREATE FUNCTION pg_temp.names(f TEXT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT COALESCE(string_agg(x, ',' ORDER BY x), '') FROM pg_temp.list(f) x
$$;

-- Disabled by default: nothing can be listed or opened.
DO $$
BEGIN
  BEGIN
    PERFORM public.list_non_pickup_tracking(pg_temp.id('acc'), pg_temp.id('logi'), 'active');
    RAISE EXCEPTION 'NR check failed: listed while disabled';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    PERFORM public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('d20'), 'apagado');
    RAISE EXCEPTION 'NR check failed: opened while disabled';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
INSERT INTO public.non_pickup_case_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE), (pg_temp.id('other'), TRUE);

-- D+19 no label; D+20 / D+29 evaluation; D+30 abandonment; collected excluded.
SELECT pg_temp.expect(pg_temp.names('active') = 'd20,d29,d30', 'active boundaries: ' || pg_temp.names('active'));
SELECT pg_temp.expect(pg_temp.names('review_offer') = 'd20,d29', 'D+20/D+29: ' || pg_temp.names('review_offer'));
SELECT pg_temp.expect(pg_temp.names('abandonment_review') = 'd30', 'D+30: ' || pg_temp.names('abandonment_review'));
-- Shared tray: a second logistics operator and the supervisor see the same cases.
SELECT pg_temp.expect((SELECT count(*) FROM pg_temp.list('active', 'logi2')) = 3, 'second operator');
SELECT pg_temp.expect((SELECT count(*) FROM pg_temp.list('active', 'sup')) = 3, 'supervisor');
SELECT pg_temp.expect((SELECT count(*) FROM pg_temp.list('active', 'logi', NULL, NULL, 'agencia d30')) = 1, 'destination search');
SELECT pg_temp.expect((SELECT count(*) FROM pg_temp.list('active', 'logi', 'none')) = 3, 'without management');
-- Keyset: one row per page (plus the look-ahead) walks the three without repeats.
SELECT pg_temp.expect((SELECT count(*) FROM pg_temp.list('active', 'logi', NULL, NULL, NULL, 1)) = 2, 'page has look-ahead');

DO $$
DECLARE who TEXT;
BEGIN
  FOREACH who IN ARRAY ARRAY['viewer', 'commercial', 'foreign'] LOOP
    BEGIN
      PERFORM public.list_non_pickup_tracking(pg_temp.id('acc'), pg_temp.id(who), 'active');
      RAISE EXCEPTION 'NR check failed: % listed account A', who;
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN
      PERFORM public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id(who), pg_temp.id('d20'), 'no');
      RAISE EXCEPTION 'NR check failed: % opened in account A', who;
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  END LOOP;
  PERFORM pg_temp.expect((SELECT count(*) FROM public.list_non_pickup_tracking(pg_temp.id('other'), pg_temp.id('foreign'), 'active')) = 0,
    'account B sees nothing of A');
END $$;

-- Opening: only at D+20 or later, once per guide.
DO $$
DECLARE r JSONB; again JSONB;
BEGIN
  r := public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('d19'), 'antes de tiempo');
  PERFORM pg_temp.expect(r ->> 'reason' = 'not_eligible', 'D+19 must not open');
  r := public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('picked'), 'recogido');
  PERFORM pg_temp.expect(r ->> 'reason' = 'not_eligible', 'collected must not open');
  r := public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('d30'), 'seguimiento');
  PERFORM pg_temp.expect((r ->> 'created')::boolean, 'D+30 opens');
  again := public.open_non_pickup_case(pg_temp.id('acc'), pg_temp.id('logi2'), pg_temp.id('d30'), 'repetido');
  PERFORM pg_temp.expect(NOT (again ->> 'created')::boolean AND again ->> 'case_id' = r ->> 'case_id', 'open is idempotent');
  INSERT INTO nr_ids VALUES ('case', (r ->> 'case_id')::uuid);
END $$;

CREATE FUNCTION pg_temp.act(actor TEXT, key TEXT, vers INTEGER, op TEXT, assignee UUID DEFAULT NULL)
RETURNS JSONB LANGUAGE sql AS $$
  SELECT public.apply_non_pickup_case_action(pg_temp.id('acc'), pg_temp.id(actor), pg_temp.id('case'), key, vers, op, 'Motivo QA', assignee)
$$;
CREATE FUNCTION pg_temp.back(actor TEXT, key TEXT, vers INTEGER, receipt UUID, digest TEXT DEFAULT repeat('a', 64))
RETURNS JSONB LANGUAGE sql AS $$
  SELECT public.confirm_non_pickup_return(pg_temp.id('acc'), pg_temp.id(actor), pg_temp.id('case'), key, vers, 'Paquete recibido', receipt,
    'account-' || pg_temp.id('acc') || '/orders/' || pg_temp.id('d30') || '/return-receipts/' || receipt || '/foto.jpg',
    digest, 'image/jpeg', 100, 'intact')
$$;

DO $$
DECLARE r JSONB; v_receipt UUID := gen_random_uuid();
BEGIN
  r := pg_temp.act('logi', 'qa-offer-0001', 1, 'mark_offered');
  PERFORM pg_temp.expect(r ->> 'status' = 'offered', 'offered');
  r := pg_temp.act('logi', 'qa-offer-0001', 1, 'mark_offered');
  PERFORM pg_temp.expect((r ->> 'replayed')::boolean AND r ->> 'row_version' = '2', 'replay');
  BEGIN
    PERFORM pg_temp.act('logi', 'qa-offer-0001', 1, 'start_return');
    RAISE EXCEPTION 'NR check failed: key reused for another action';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  r := pg_temp.act('logi', 'qa-stale-0001', 1, 'start_return');
  PERFORM pg_temp.expect(r ->> 'reason' = 'stale_version', 'stale');
  r := pg_temp.act('logi', 'qa-refer-bad1', 2, 'refer', pg_temp.id('foreign'));
  PERFORM pg_temp.expect(r ->> 'reason' = 'invalid_assignee', 'cannot refer to another account');
  r := pg_temp.act('logi', 'qa-refer-bad2', 2, 'refer', pg_temp.id('viewer'));
  PERFORM pg_temp.expect(r ->> 'reason' = 'invalid_assignee', 'cannot refer to a viewer');
  r := pg_temp.act('logi', 'qa-refer-0001', 2, 'refer', pg_temp.id('logi2'));
  PERFORM pg_temp.expect(r ->> 'status' = 'referred', 'referred');
  PERFORM pg_temp.expect((SELECT assigned_user_id = pg_temp.id('logi2') FROM public.non_pickup_cases WHERE id = pg_temp.id('case')), 'assignee stored');
  PERFORM pg_temp.expect((SELECT count(*) FROM pg_temp.list('active', 'logi', NULL, pg_temp.id('logi2'))) = 1, 'assignee filter');
  r := pg_temp.back('logi', 'qa-back-early1', 3, gen_random_uuid());
  PERFORM pg_temp.expect(r ->> 'reason' = 'invalid_transition', 'no receipt before a return started');
  r := pg_temp.act('logi', 'qa-return-0001', 3, 'start_return');
  PERFORM pg_temp.expect(r ->> 'status' = 'in_return', 'in return');
  PERFORM pg_temp.expect(pg_temp.names('active') = 'd20,d29,d30', 'in return stays active');
  r := pg_temp.act('logi', 'qa-close-early', 4, 'resolve');
  PERFORM pg_temp.expect(r ->> 'reason' = 'invalid_transition', 'logistics cannot close a return in transit');
  r := pg_temp.back('sup', 'qa-back-sup001', 4, gen_random_uuid());
  PERFORM pg_temp.expect(r ->> 'reason' = 'logistics_verifier_required', 'only logistics confirms the physical return');
  BEGIN
    PERFORM public.confirm_non_pickup_return(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('case'), 'qa-back-path01', 4, 'x',
      gen_random_uuid(), 'account-' || pg_temp.id('other') || '/x.jpg', repeat('a', 64), 'image/jpeg', 100, 'intact');
    RAISE EXCEPTION 'NR check failed: foreign storage path accepted';
  EXCEPTION WHEN check_violation THEN NULL; END;
  r := pg_temp.back('logi', 'qa-back-00001', 4, v_receipt);
  PERFORM pg_temp.expect(r ->> 'status' = 'returned' AND r ->> 'receipt_id' = v_receipt::text, 'returned with evidence');
  r := pg_temp.back('logi', 'qa-back-00001', 4, gen_random_uuid());
  PERFORM pg_temp.expect((r ->> 'replayed')::boolean AND r ->> 'receipt_id' = v_receipt::text, 'retry returns the first receipt');
  PERFORM pg_temp.expect((SELECT count(*) FROM public.non_pickup_return_receipts) = 1, 'one receipt');
  PERFORM pg_temp.expect(pg_temp.names('active') = 'd20,d29,d30', 'returned stays active');
  r := pg_temp.act('logi', 'qa-resolve-001', 5, 'resolve');
  PERFORM pg_temp.expect(r ->> 'status' = 'resolved', 'resolved');
  PERFORM pg_temp.expect(pg_temp.names('active') = 'd20,d29', 'only resolved leaves the active list');
  PERFORM pg_temp.expect(pg_temp.names('resolved') = 'd30', 'history');
  r := pg_temp.act('logi', 'qa-reopen-0001', 6, 'reopen');
  PERFORM pg_temp.expect(r ->> 'reason' = 'supervisor_required', 'logistics cannot reopen');
  r := pg_temp.act('sup', 'qa-reopen-0002', 6, 'reopen');
  PERFORM pg_temp.expect(r ->> 'status' = 'in_review', 'supervisor reopens');
  r := pg_temp.act('logi', 'qa-return-0002', 7, 'start_return');
  r := pg_temp.act('sup', 'qa-exception-1', 8, 'resolve');
  PERFORM pg_temp.expect(r ->> 'status' = 'resolved', 'supervisor exception closes a return in transit');
  r := pg_temp.act('sup', 'qa-reopen-0003', 9, 'reopen');
  PERFORM pg_temp.expect((SELECT count(*) = 10 AND bool_and(actor_name <> '') FROM public.non_pickup_case_events
    WHERE case_id = pg_temp.id('case')), 'one named event per accepted change');
END $$;

-- History is append-only.
DO $$
BEGIN
  BEGIN
    UPDATE public.non_pickup_case_events SET reason = 'alterado';
    RAISE EXCEPTION 'NR check failed: history updated';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    UPDATE public.non_pickup_return_receipts SET parcel_condition = 'damaged';
    RAISE EXCEPTION 'NR check failed: receipt updated';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

-- Nothing outside the new tables changed so far.
SELECT pg_temp.expect(
  b.orders = (SELECT md5(COALESCE(string_agg(t::text, '' ORDER BY t::text), '')) FROM public.order_confirmations t)
  AND b.shipments = (SELECT md5(COALESCE(string_agg(t::text, '' ORDER BY t::text), '')) FROM public.order_shipments t)
  AND b.shipment_events = (SELECT md5(COALESCE(string_agg(t::text, '' ORDER BY t::text), '')) FROM public.order_shipment_events t)
  AND b.alerts = (SELECT count(*) FROM public.order_shipment_alerts)
  AND b.messages = (SELECT count(*) FROM public.messages)
  AND b.notifications = (SELECT count(*) FROM public.notifications)
  AND b.incidents = (SELECT count(*) FROM public.logistics_incidents), 'no business side effects') FROM nr_before b;

-- An open case survives a later change of the shipment: it is listed from the case, not from tracking.
DO $$
DECLARE r JSONB;
BEGIN
  r := public.apply_shipment_poll(pg_temp.id('acc'), pg_temp.id('d30'), NULL, 1, now(), now(), 'cron', 'ok', 200, 10,
    'delivered', '{}'::jsonb, 'h', NULL, NULL, FALSE, NULL, now());
  PERFORM pg_temp.expect(r ->> 'applied' = 'true', 'late pickup');
  PERFORM pg_temp.expect(pg_temp.names('active') = 'd20,d29,d30', 'open case did not disappear: ' || pg_temp.names('active'));
  PERFORM pg_temp.expect((SELECT situation = 'picked_up' FROM public.list_non_pickup_tracking(pg_temp.id('acc'), pg_temp.id('logi'), 'active')
    WHERE order_id = pg_temp.id('d30')), 'situation shown');
END $$;

-- RLS: same-account logistics and supervisor read; viewer, commercial and account B read nothing; no browser writes.
CREATE FUNCTION pg_temp.visible(actor TEXT) RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE n INTEGER; who UUID := pg_temp.id(actor);
BEGIN
  PERFORM set_config('request.jwt.claim.sub', who::text, TRUE);
  PERFORM set_config('request.jwt.claims', json_build_object('sub', who, 'role', 'authenticated')::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT (SELECT count(*) FROM public.non_pickup_cases) + (SELECT count(*) FROM public.non_pickup_return_receipts) INTO n;
  RESET ROLE;
  RETURN n;
END $$;
SELECT pg_temp.expect(pg_temp.visible('logi') = 2 AND pg_temp.visible('sup') = 2, 'authorized readers');
SELECT pg_temp.expect(pg_temp.visible('viewer') = 0 AND pg_temp.visible('commercial') = 0 AND pg_temp.visible('foreign') = 0, 'denied readers');
SELECT pg_temp.expect(NOT (
  has_table_privilege('authenticated', 'public.non_pickup_cases', 'INSERT')
  OR has_table_privilege('authenticated', 'public.non_pickup_cases', 'UPDATE')
  OR has_table_privilege('authenticated', 'public.non_pickup_case_events', 'DELETE')
  OR has_table_privilege('authenticated', 'public.non_pickup_case_requests', 'SELECT')
  OR has_table_privilege('anon', 'public.non_pickup_cases', 'SELECT')
  OR has_function_privilege('authenticated', 'public.apply_non_pickup_case_action(uuid,uuid,uuid,text,integer,text,text,uuid)', 'EXECUTE')
  OR has_function_privilege('authenticated', 'public.open_non_pickup_case(uuid,uuid,uuid,text)', 'EXECUTE')
  OR has_function_privilege('authenticated', 'public.confirm_non_pickup_return(uuid,uuid,uuid,text,integer,text,uuid,text,text,text,integer,text)', 'EXECUTE')
), 'browser privileges');

ROLLBACK;
SELECT 'F3_NR_TRACKING_PASS' AS result;
