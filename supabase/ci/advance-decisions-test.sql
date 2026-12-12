-- D03 / D05 advance decisions on the real migrations. Synthetic data, disposable database, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ad_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);
CREATE FUNCTION pg_temp.id(name TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT v FROM ad_ids WHERE k = name $$;
CREATE FUNCTION pg_temp.expect(ok BOOLEAN, label TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'AD check failed: %', label; END IF;
END $$;

DO $$
DECLARE k TEXT; u UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['sup', 'logi', 'cob', 'comm', 'viewer', 'foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'ad-' || k || '@example.invalid');
    INSERT INTO ad_ids VALUES (k, u);
  END LOOP;
  INSERT INTO ad_ids SELECT 'acc', account_id FROM public.profiles WHERE user_id = pg_temp.id('sup');
  INSERT INTO ad_ids SELECT 'other', account_id FROM public.profiles WHERE user_id = pg_temp.id('foreign');
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'agent'
   WHERE user_id IN (pg_temp.id('logi'), pg_temp.id('cob'), pg_temp.id('comm'));
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'viewer' WHERE user_id = pg_temp.id('viewer');
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id IN (pg_temp.id('logi'), pg_temp.id('viewer'));
  UPDATE public.profiles SET operational_role = 'commercial' WHERE user_id IN (pg_temp.id('comm'), pg_temp.id('cob'));
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.id('sup'), pg_temp.id('foreign'));
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ad_ids WHERE ad_ids.k IN ('acc', 'other')
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_payment_settings (account_id, order_payments_enabled)
    SELECT v, TRUE FROM ad_ids WHERE ad_ids.k IN ('acc', 'other')
    ON CONFLICT (account_id) DO UPDATE SET order_payments_enabled = TRUE;
  INSERT INTO public.logistics_incident_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);
  INSERT INTO public.non_pickup_case_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);
END $$;

-- Orders with S/100 each: 'cancel' (cancelled with S/80 confirmed), 'late' (late-cancellation request), 'nopick' (not picked up),
-- 'pend' (not picked up, a payment still unconfirmed), 'nomoney' (not picked up, nothing paid), 'plain' (no case).
DO $$
DECLARE v_kind TEXT; v_order UUID; v_contact UUID; v_conv UUID; n INTEGER := 0;
BEGIN
  FOREACH v_kind IN ARRAY ARRAY['cancel', 'late', 'nopick', 'pend', 'nomoney', 'plain'] LOOP
    n := n + 1;
    v_order := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    INSERT INTO public.contacts (id, user_id, account_id, phone, name)
      VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '5199966000' || n, 'AD synthetic');
    INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
    INSERT INTO public.order_confirmations
      (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente ' || v_kind, '900000000', 'Producto sintetico', 1, 100, 'Lima', 'V', 'V', 'AD-' || v_kind, 'held');
    INSERT INTO ad_ids VALUES (v_kind, v_order);
    IF v_kind IN ('late', 'nopick', 'pend') THEN
      INSERT INTO public.order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, confirmed_at, confirmed_by_name)
        VALUES (pg_temp.id('acc'), v_order, 'AD-pay-' || v_kind, 30, 'advance', now(), 'confirmed', 'V', now(), 'V');
    END IF;
    IF v_kind IN ('nopick', 'pend', 'nomoney') THEN
      INSERT INTO public.non_pickup_cases (account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis)
        VALUES (pg_temp.id('acc'), v_order, 'h-' || v_kind, '***1', current_date - 25, 'calendar_date');
    END IF;
  END LOOP;
  INSERT INTO public.order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name)
    VALUES (pg_temp.id('acc'), pg_temp.id('pend'), 'AD-pay-unconfirmed', 20, 'balance', now(), 'recorded', 'V');
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.id('acc'), pg_temp.id('cancel'), 'sintetica', pg_temp.id('sup'), 'Sup', 80, TRUE);
END $$;

DO $$
DECLARE v_incident UUID;
BEGIN
  v_incident := (public.create_logistics_incident(pg_temp.id('acc'), pg_temp.id('sup'), 'ad-late-incident', 'AUD-12', 'order', pg_temp.id('late'), '',
    'solicitud tardia sintetica', NULL, NULL, jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'synthetic')), now()) ->> 'incident_id')::uuid;
  INSERT INTO ad_ids VALUES ('incident', v_incident);
  INSERT INTO public.late_cancellation_requests
    (account_id, order_id, incident_id, request_key, reason, situation, facts, requested_by, requested_by_name, requested_by_role, created_at)
    VALUES (pg_temp.id('acc'), pg_temp.id('late'), v_incident, 'ad-late-request', 'sintetica', 'voucher', '{}', pg_temp.id('sup'), 'Sup', 'supervisor', now());
END $$;

CREATE FUNCTION pg_temp.dec(who TEXT, ord TEXT, rkey TEXT, ver INTEGER, decision TEXT, amount NUMERIC DEFAULT NULL, support TEXT DEFAULT NULL,
                            acc TEXT DEFAULT 'acc')
RETURNS JSONB LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.record_order_advance_decision(pg_temp.id(acc), pg_temp.id(who), pg_temp.id(ord), rkey, ver, decision, amount, 'motivo sintetico', support);
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN
  RETURN jsonb_build_object('denied', SQLSTATE);
END $$;
CREATE FUNCTION pg_temp.rec(who TEXT, ord TEXT, rkey TEXT, amount NUMERIC, op TEXT, hash TEXT) RETURNS JSONB LANGUAGE plpgsql AS $$
DECLARE r UUID := gen_random_uuid();
BEGIN
  RETURN public.record_order_cancellation_refund(
    pg_temp.id('acc'), pg_temp.id(who), pg_temp.id(ord), rkey, r, amount, 'Yape', op, (now() AT TIME ZONE 'America/Lima')::date, 'devolucion sintetica',
    'account-' || pg_temp.id('acc') || '/orders/' || pg_temp.id(ord) || '/refund-proofs/' || r || '/p.png', repeat(hash, 64), 'image/png', 10);
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN
  RETURN jsonb_build_object('denied', SQLSTATE);
END $$;

-- Off by default.
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-off-0001', 0, 'pending') ->> 'denied' = '42501', 'off by default');
INSERT INTO public.order_advance_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);
INSERT INTO public.order_cancellation_refund_settings (account_id, recording_enabled) VALUES (pg_temp.id('acc'), TRUE);

-- Collections is a limited permission: nothing without the grant, only owner/admin grants it, and it keeps its history.
SELECT pg_temp.expect(pg_temp.dec('cob', 'cancel', 'ad-cob-0000', 0, 'pending') ->> 'denied' = '42501', 'no grant, no access');
DO $$
BEGIN
  PERFORM public.set_advance_collections_member(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('cob'), TRUE);
  RAISE EXCEPTION 'AD check failed: an agent granted the permission';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END $$;
DO $$
BEGIN
  PERFORM public.set_advance_collections_member(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('foreign'), TRUE);
  RAISE EXCEPTION 'AD check failed: a foreign member was granted';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END $$;
SELECT pg_temp.expect((public.set_advance_collections_member(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('cob'), TRUE) ->> 'changed') = 'true', 'grant');
SELECT pg_temp.expect((public.set_advance_collections_member(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('cob'), TRUE) ->> 'changed') = 'false', 'grant twice');

SELECT pg_temp.expect(pg_temp.dec('comm', 'cancel', 'ad-com-0001', 0, 'pending') ->> 'denied' = '42501', 'commercial refused');
SELECT pg_temp.expect(pg_temp.dec('viewer', 'cancel', 'ad-vie-0001', 0, 'pending') ->> 'denied' = '42501', 'viewer refused');
SELECT pg_temp.expect(pg_temp.dec('foreign', 'cancel', 'ad-for-0001', 0, 'pending') ->> 'denied' = '42501', 'foreign actor refused');
SELECT pg_temp.expect(pg_temp.dec('sup', 'plain', 'ad-pla-0001', 0, 'pending') ->> 'reason' = 'no_advance_case', 'order without case');

-- Validation.
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-val-0001', 0, 'yes') ->> 'denied' = '22023', 'yes needs an amount');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-val-0002', 0, 'no') ->> 'denied' = '22023', 'no needs support');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-val-0003', 0, 'pending', 10) ->> 'denied' = '22023', 'pending has no amount');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-val-0004', 0, 'yes', 80.01) ->> 'reason' = 'exceeds_paid', 'cap is the confirmed money');
SELECT pg_temp.expect(pg_temp.dec('sup', 'nomoney', 'ad-val-0005', 0, 'yes', 1) ->> 'reason' = 'no_confirmed_payment', 'nothing confirmed');

-- The three areas record and correct; every revision keeps actor, date, previous and new value and reason.
SELECT pg_temp.expect(pg_temp.dec('logi', 'cancel', 'ad-rev-0001', 0, 'pending') ->> 'version' = '1', 'logistics records');
SELECT pg_temp.expect(pg_temp.dec('logi', 'cancel', 'ad-rev-0001', 0, 'pending') ->> 'replayed' = 'true', 'replay');
SELECT pg_temp.expect(pg_temp.dec('logi', 'cancel', 'ad-rev-0001', 0, 'yes', 5) ->> 'denied' = '22023', 'key reused with other data');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-rev-0002', 0, 'yes', 50) ->> 'reason' = 'stale_version', 'stale version');
SELECT pg_temp.expect(pg_temp.rec('sup', 'cancel', 'ad-rf-pending', 10, 'op-p', '1') ->> 'reason' = 'decision_required', 'pending executes nothing');
SELECT pg_temp.expect(pg_temp.dec('cob', 'cancel', 'ad-rev-0003', 1, 'no', NULL, 'contrato sintetico') ->> 'version' = '2', 'collections corrects');
SELECT pg_temp.expect(pg_temp.rec('sup', 'cancel', 'ad-rf-no', 10, 'op-n', '2') ->> 'reason' = 'decision_required', 'no: nothing is recorded as returned');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-rev-0004', 2, 'yes', 50) ->> 'version' = '3', 'supervisor corrects to partial');
SELECT pg_temp.expect((SELECT array_agg(decision || ':' || COALESCE(previous_decision, '-') || ':' || actor_area ORDER BY version)
  FROM public.order_advance_decisions WHERE order_id = pg_temp.id('cancel'))
  = ARRAY['pending:-:logistics', 'no:pending:collections', 'yes:no:supervisor'], 'full history with previous values and area');
DO $$
BEGIN
  BEGIN UPDATE public.order_advance_decisions SET decision = 'no'; RAISE EXCEPTION 'AD check failed: update accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN DELETE FROM public.order_advance_decisions; RAISE EXCEPTION 'AD check failed: delete accepted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

-- Planned is not performed: the refund record is capped by the plan, and the plan cannot go below what was performed.
SELECT pg_temp.expect(pg_temp.rec('cob', 'cancel', 'ad-rf-over', 50.01, 'op-1', 'a') ->> 'reason' = 'exceeds_planned', 'over the plan');
SELECT pg_temp.expect(pg_temp.rec('cob', 'cancel', 'ad-rf-0001', 20, 'op-1', 'a') ->> 'remaining' = '30.00', 'collections records a performed refund');
SELECT pg_temp.expect(pg_temp.rec('logi', 'cancel', 'ad-rf-0002', 10, 'op-2', 'b') ->> 'remaining' = '20.00', 'logistics records a performed refund');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-rev-0005', 3, 'yes', 29) ->> 'reason' = 'below_refunded', 'plan below performed');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-rev-0006', 3, 'no', NULL, 'x') ->> 'reason' = 'refund_already_recorded', 'no over a performed refund');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-rev-0007', 3, 'pending') ->> 'reason' = 'refund_already_recorded', 'pending over a performed refund');
SELECT pg_temp.expect(pg_temp.dec('sup', 'cancel', 'ad-rev-0008', 3, 'yes', 80) ->> 'version' = '4', 'plan raised to total');

-- Voiding stays with the Supervisor.
CREATE FUNCTION pg_temp.void(who TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.void_order_cancellation_refund(pg_temp.id('acc'), pg_temp.id(who), pg_temp.id('cancel'),
    (SELECT id FROM public.order_cancellation_refunds WHERE request_key = 'ad-rf-0002'), 'error sintetico') ->> 'changed';
EXCEPTION WHEN insufficient_privilege THEN RETURN 'denied';
END $$;
SELECT pg_temp.expect(pg_temp.void('logi') = 'denied' AND pg_temp.void('cob') = 'denied', 'only supervisor voids');
SELECT pg_temp.expect(pg_temp.void('sup') = 'true', 'supervisor voids');

-- Late cancellation: "pending" (or confirmed money with no decision) keeps the AUD-12 case open.
CREATE FUNCTION pg_temp.close_incident(rkey TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v INTEGER;
BEGIN
  SELECT row_version INTO v FROM public.logistics_incidents WHERE id = pg_temp.id('incident');
  RETURN public.resolve_logistics_incident(pg_temp.id('acc'), pg_temp.id('sup'), rkey, pg_temp.id('incident'), v, 'resuelto sintetico',
    jsonb_build_array(jsonb_build_object('kind', 'note', 'note', 'synthetic'))) ->> 'status';
EXCEPTION WHEN raise_exception THEN RETURN SQLERRM;
END $$;
SELECT public.assign_logistics_incident(pg_temp.id('acc'), pg_temp.id('sup'), 'ad-late-assign', pg_temp.id('incident'),
  (SELECT row_version FROM public.logistics_incidents WHERE id = pg_temp.id('incident')), pg_temp.id('sup'), 'revisar') IS NOT NULL;
SELECT pg_temp.expect(pg_temp.close_incident('ad-close-0001') = 'advance_decision_pending', 'confirmed money, no decision: open');
SELECT pg_temp.expect(pg_temp.dec('cob', 'late', 'ad-late-0001', 0, 'pending') ->> 'ok' = 'true', 'late pending');
SELECT pg_temp.expect(pg_temp.close_incident('ad-close-0002') = 'advance_decision_pending', 'pending: open');
SELECT pg_temp.expect(pg_temp.dec('logi', 'late', 'ad-late-0002', 1, 'yes', 30) ->> 'ok' = 'true', 'late yes');
SELECT pg_temp.expect(pg_temp.close_incident('ad-close-0003') = 'resolved', 'decided: the case can close');
SELECT pg_temp.expect((SELECT context = 'late_cancellation' FROM public.order_advance_decisions WHERE order_id = pg_temp.id('late') AND version = 1), 'context late');
-- A performed refund on a late cancellation (the order is not cancelled).
SELECT pg_temp.expect(pg_temp.rec('logi', 'late', 'ad-rf-late', 30, 'op-l', 'c') ->> 'remaining' = '0.00', 'refund without cancellation');

-- Not picked up: same rule, and ambiguous payments block a performed refund.
CREATE FUNCTION pg_temp.close_case(ord TEXT, rkey TEXT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE c public.non_pickup_cases%ROWTYPE;
BEGIN
  SELECT * INTO c FROM public.non_pickup_cases WHERE order_id = pg_temp.id(ord);
  RETURN public.apply_non_pickup_case_action(pg_temp.id('acc'), pg_temp.id('cob'), c.id, rkey, c.row_version, 'resolve', 'cierre sintetico') ->> 'status';
EXCEPTION WHEN raise_exception THEN RETURN SQLERRM;
END $$;
SELECT pg_temp.expect(pg_temp.close_case('nopick', 'ad-np-close-1') = 'advance_decision_pending', 'non pickup stays open');
SELECT pg_temp.expect(pg_temp.dec('sup', 'nopick', 'ad-np-0001', 0, 'no', NULL, 'condiciones sinteticas') ->> 'ok' = 'true', 'non pickup no');
SELECT pg_temp.expect(pg_temp.close_case('nopick', 'ad-np-close-2') = 'resolved', 'collections closes the follow-up once decided');
SELECT pg_temp.expect(pg_temp.close_case('nomoney', 'ad-np-close-3') = 'resolved', 'no money: nothing to decide');
SELECT pg_temp.expect((SELECT actor_area = 'collections' FROM public.non_pickup_case_events WHERE order_id = pg_temp.id('nomoney') AND action = 'resolve'), 'history keeps the area');
SELECT pg_temp.expect(pg_temp.dec('sup', 'pend', 'ad-amb-0001', 0, 'yes', 30) ->> 'ok' = 'true', 'plan with an unconfirmed payment');
SELECT pg_temp.expect(pg_temp.rec('sup', 'pend', 'ad-rf-amb', 10, 'op-a', 'd') ->> 'reason' = 'unreconciled_payments', 'reconcile first');

-- Tray.
SELECT pg_temp.expect((SELECT count(*) = 0 FROM public.list_order_advances(pg_temp.id('acc'), pg_temp.id('cob'), 'all', pg_temp.id('plain'))), 'plain not listed');
SELECT pg_temp.expect((SELECT count(*) = 5 FROM public.list_order_advances(pg_temp.id('acc'), pg_temp.id('cob'), 'all')), 'five cases');
SELECT pg_temp.expect((SELECT array_agg(order_id) @> ARRAY[pg_temp.id('cancel'), pg_temp.id('pend')] AND count(*) = 2
  FROM public.list_order_advances(pg_temp.id('acc'), pg_temp.id('logi'), 'open')), 'open = still owed or undecided');
SELECT pg_temp.expect((SELECT count(*) = 1 FROM public.list_order_advances(pg_temp.id('acc'), pg_temp.id('sup'), 'no')), 'filter no');

-- No money, order or cancellation was written by any of this.
SELECT pg_temp.expect((SELECT count(*) = 4 AND sum(amount) = 110 FROM public.order_payments WHERE account_id = pg_temp.id('acc')), 'payments untouched');
SELECT pg_temp.expect((SELECT paid_confirmed = 80 AND refund_required FROM public.order_cancellations WHERE order_id = pg_temp.id('cancel')), 'cancellation untouched');
SELECT pg_temp.expect((SELECT count(*) = 1 FROM public.order_cancellations WHERE account_id = pg_temp.id('acc')), 'no order was cancelled');

-- RLS and grants.
SELECT pg_temp.expect(NOT has_table_privilege('authenticated', 'public.order_advance_decisions', 'INSERT'), 'no browser insert');
SELECT pg_temp.expect(NOT has_table_privilege('service_role', 'public.order_advance_decisions', 'INSERT'), 'only the RPC inserts');
SELECT pg_temp.expect(NOT has_function_privilege('authenticated', 'public.record_order_advance_decision(uuid,uuid,uuid,text,integer,text,numeric,text,text)', 'EXECUTE'), 'no browser rpc');
SELECT pg_temp.expect(NOT has_table_privilege('authenticated', 'public.advance_collections_members', 'SELECT'), 'grants are not browsable');
GRANT SELECT ON ad_ids TO authenticated;
CREATE FUNCTION pg_temp.visible(who TEXT, tbl TEXT) RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE n INTEGER;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(who), 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id(who)::text, TRUE);
  SET LOCAL ROLE authenticated;
  EXECUTE format('SELECT count(*) FROM public.%I', tbl) INTO n;
  RESET ROLE;
  RETURN n;
END $$;
SELECT pg_temp.expect(pg_temp.visible('cob', 'order_advance_decisions') > 0 AND pg_temp.visible('cob', 'order_cancellation_refunds') > 0, 'collections reads');
SELECT pg_temp.expect(pg_temp.visible('comm', 'order_advance_decisions') = 0 AND pg_temp.visible('viewer', 'order_advance_decisions') = 0, 'commercial and viewer read nothing');
SELECT pg_temp.expect(pg_temp.visible('foreign', 'order_advance_decisions') = 0, 'foreign reads nothing');

-- Revocation takes effect at once and is recorded.
SELECT pg_temp.expect((public.set_advance_collections_member(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('cob'), FALSE) ->> 'changed') = 'true', 'revoke');
SELECT pg_temp.expect(pg_temp.dec('cob', 'cancel', 'ad-after-revoke', 4, 'yes', 80) ->> 'denied' = '42501', 'revoked');
SELECT pg_temp.expect(pg_temp.visible('cob', 'order_advance_decisions') = 0, 'revoked reads nothing');
SELECT pg_temp.expect((SELECT array_agg(allowed ORDER BY created_at) = ARRAY[TRUE, FALSE] FROM public.advance_collections_member_events), 'permission history');

\echo F3_ADVANCE_DECISIONS_PASS
ROLLBACK;
