-- D04 recovered units on the real migrations: verification, exclusive hold, sale proposal, blockers. Synthetic data, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ru_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);
CREATE FUNCTION pg_temp.id(name TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT v FROM ru_ids WHERE k = name $$;
CREATE FUNCTION pg_temp.expect(ok BOOLEAN, label TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'RU check failed: %', label; END IF;
END $$;

DO $$
DECLARE k TEXT; u UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['sup', 'logi', 'cob', 'comm', 'foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'ru-' || k || '@example.invalid');
    INSERT INTO ru_ids VALUES (k, u);
  END LOOP;
  INSERT INTO ru_ids SELECT 'acc', account_id FROM public.profiles WHERE user_id = pg_temp.id('sup');
  INSERT INTO ru_ids SELECT 'other', account_id FROM public.profiles WHERE user_id = pg_temp.id('foreign');
  UPDATE public.profiles SET account_id = pg_temp.id('acc'), account_role = 'agent'
   WHERE user_id IN (pg_temp.id('logi'), pg_temp.id('cob'), pg_temp.id('comm'));
  UPDATE public.profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.id('logi');
  UPDATE public.profiles SET operational_role = 'commercial' WHERE user_id = pg_temp.id('comm');
  UPDATE public.profiles SET operational_role = 'supervisor' WHERE user_id IN (pg_temp.id('sup'), pg_temp.id('foreign'));
  INSERT INTO public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled)
    SELECT v, TRUE, TRUE FROM ru_ids WHERE ru_ids.k IN ('acc', 'other')
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  INSERT INTO public.order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (pg_temp.id('acc'), TRUE)
    ON CONFLICT (account_id) DO UPDATE SET shalom_tracking_enabled = TRUE;
  INSERT INTO public.non_pickup_case_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE), (pg_temp.id('other'), TRUE);
  PERFORM public.set_advance_collections_member(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('cob'), TRUE);
END $$;

-- Returned parcels: 'good', 'bad' (damaged), 'picked' (the original customer ends up with it), 'unpaid' (payment unconfirmed);
-- 'transit' is still on its way back; 'new1' is an ordinary new order created by Commercial; 'dead' a cancelled one.
DO $$
DECLARE v_kind TEXT; v_order UUID; v_contact UUID; v_conv UUID; v_case UUID; v_receipt UUID; n INTEGER := 0;
BEGIN
  FOREACH v_kind IN ARRAY ARRAY['good', 'bad', 'picked', 'unpaid', 'transit', 'new1', 'dead'] LOOP
    n := n + 1;
    v_order := gen_random_uuid(); v_contact := gen_random_uuid(); v_conv := gen_random_uuid();
    INSERT INTO public.contacts (id, user_id, account_id, phone, name)
      VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '5199944000' || n, 'RU synthetic');
    INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
    INSERT INTO public.order_confirmations
      (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente ' || v_kind, '900000000', 'Producto sintetico', 1, 120, 'Lima', 'V', 'V', 'RU-' || v_kind, 'held');
    INSERT INTO ru_ids VALUES (v_kind, v_order);
    IF v_kind IN ('new1', 'dead') THEN CONTINUE; END IF;
    v_case := gen_random_uuid(); v_receipt := gen_random_uuid();
    INSERT INTO public.non_pickup_cases (id, account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis, management_status)
      VALUES (v_case, pg_temp.id('acc'), v_order, 'h-' || v_kind, '***1', current_date - 35, 'calendar_date',
              CASE WHEN v_kind = 'transit' THEN 'in_return' ELSE 'returned' END);
    INSERT INTO ru_ids VALUES ('case_' || v_kind, v_case);
    IF v_kind <> 'transit' THEN
      INSERT INTO public.non_pickup_return_receipts
        (id, account_id, case_id, order_id, storage_path, sha256, mime_type, size_bytes, parcel_condition, received_by, received_by_name)
        VALUES (v_receipt, pg_temp.id('acc'), v_case, v_order,
                'account-' || pg_temp.id('acc') || '/orders/' || v_order || '/return-receipts/' || v_receipt || '/r.png',
                repeat('a', 64), 'image/png', 10, 'intact', pg_temp.id('logi'), 'Logi');
    END IF;
  END LOOP;
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (pg_temp.id('acc'), pg_temp.id('dead'), 'sintetica', pg_temp.id('sup'), 'Sup', 0, FALSE);
END $$;

CREATE FUNCTION pg_temp.verify(who TEXT, kase TEXT, rkey TEXT, ver INTEGER, matches BOOLEAN DEFAULT TRUE, cond TEXT DEFAULT 'intact')
RETURNS JSONB LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.verify_non_pickup_unit(pg_temp.id('acc'), pg_temp.id(who), pg_temp.id('case_' || kase), rkey, ver, matches, cond, 'verificacion sintetica');
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN RETURN jsonb_build_object('denied', SQLSTATE);
END $$;
CREATE FUNCTION pg_temp.unit(kase TEXT) RETURNS public.non_pickup_recovered_units LANGUAGE sql AS $$
  SELECT * FROM public.non_pickup_recovered_units WHERE case_id = pg_temp.id('case_' || kase)
$$;
CREATE FUNCTION pg_temp.hold(who TEXT, kase TEXT, rkey TEXT, action TEXT, ver INTEGER DEFAULT NULL) RETURNS JSONB LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.set_non_pickup_unit_reservation(pg_temp.id('acc'), pg_temp.id(who), (pg_temp.unit(kase)).id, rkey,
    COALESCE(ver, (pg_temp.unit(kase)).row_version), action, 'reserva sintetica', 'comprador sintetico', 24);
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN RETURN jsonb_build_object('denied', SQLSTATE);
END $$;
CREATE FUNCTION pg_temp.propose(who TEXT, kase TEXT, rkey TEXT, price NUMERIC, expenses JSONB, neworder TEXT) RETURNS JSONB LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.save_non_pickup_resale_proposal(pg_temp.id('acc'), pg_temp.id(who), (pg_temp.unit(kase)).id, rkey,
    (pg_temp.unit(kase)).row_version, price, expenses, CASE WHEN neworder IS NULL THEN NULL ELSE pg_temp.id(neworder) END, 'propuesta sintetica');
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN RETURN jsonb_build_object('denied', SQLSTATE);
END $$;

-- Off by default.
SELECT pg_temp.expect(pg_temp.verify('logi', 'good', 'ru-off-0001', 0) ->> 'denied' = '42501', 'off by default');
INSERT INTO public.non_pickup_unit_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);

-- Verification is a physical operation: Logistics only, with the return on file.
SELECT pg_temp.expect(pg_temp.verify('sup', 'good', 'ru-ver-0001', 0) ->> 'reason' = 'logistics_verifier_required', 'supervisor does not verify');
SELECT pg_temp.expect(pg_temp.verify('cob', 'good', 'ru-ver-0002', 0) ->> 'reason' = 'logistics_verifier_required', 'collections does not verify');
SELECT pg_temp.expect(pg_temp.verify('comm', 'good', 'ru-ver-0003', 0) ->> 'denied' = '42501', 'commercial refused');
SELECT pg_temp.expect(pg_temp.verify('logi', 'transit', 'ru-ver-0004', 0) ->> 'reason' = 'return_not_confirmed', 'not returned yet');
SELECT pg_temp.expect(pg_temp.verify('logi', 'good', 'ru-ver-0005', 0) ->> 'status' = 'available', 'verified: available');
SELECT pg_temp.expect(pg_temp.verify('logi', 'good', 'ru-ver-0005', 0) ->> 'replayed' = 'true', 'replay');
SELECT pg_temp.expect(pg_temp.verify('logi', 'good', 'ru-ver-0006', 0) ->> 'reason' = 'stale_version', 'one unit per return');
SELECT pg_temp.expect(pg_temp.verify('logi', 'bad', 'ru-ver-0007', 0, TRUE, 'damaged') ->> 'status' = 'not_available', 'damaged');
SELECT pg_temp.expect(pg_temp.verify('logi', 'picked', 'ru-ver-0008', 0) ->> 'status' = 'available', 'picked verified');
SELECT pg_temp.expect(pg_temp.verify('logi', 'unpaid', 'ru-ver-0009', 0) ->> 'status' = 'available', 'unpaid verified');

-- Exclusive hold, with its blockers.
SELECT pg_temp.expect(pg_temp.hold('cob', 'good', 'ru-hold-cob', 'reserve') ->> 'reason' = 'logistics_or_supervisor_required', 'collections does not hold goods');
SELECT pg_temp.expect(pg_temp.hold('sup', 'bad', 'ru-hold-bad', 'reserve') -> 'blockers' ? 'not_available', 'not available');
INSERT INTO public.order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name)
  VALUES (pg_temp.id('acc'), pg_temp.id('unpaid'), 'RU-pay', 20, 'balance', now(), 'recorded', 'V');
SELECT pg_temp.expect(pg_temp.hold('sup', 'unpaid', 'ru-hold-amb', 'reserve') -> 'blockers' ? 'ambiguous_payment', 'ambiguous payment');
INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode, created_by)
  VALUES (pg_temp.id('picked'), pg_temp.id('acc'), '87654321', 'CD34', 'delivered', 'delivered', 0, pg_temp.id('sup'));
SELECT pg_temp.expect(pg_temp.hold('logi', 'picked', 'ru-hold-pick', 'reserve') -> 'blockers' ? 'original_pickup', 'picked up by the original customer');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-early', 90, '[]', NULL) ->> 'reason' = 'not_reserved', 'no proposal without hold');
SELECT pg_temp.expect(pg_temp.hold('logi', 'good', 'ru-hold-0001', 'reserve') ->> 'status' = 'reserved', 'held');
SELECT pg_temp.expect(pg_temp.hold('sup', 'good', 'ru-hold-0002', 'reserve') ->> 'reason' = 'already_reserved', 'exclusive');
SELECT pg_temp.expect(pg_temp.hold('sup', 'good', 'ru-hold-0003', 'reserve', 1) ->> 'reason' = 'stale_version', 'stale');
SELECT pg_temp.expect(pg_temp.verify('logi', 'good', 'ru-ver-held', 2) ->> 'reason' = 'unit_reserved', 'release before re-verifying');
DO $$
BEGIN
  INSERT INTO public.non_pickup_unit_reservations (account_id, unit_id, held_for, requested_by, requested_by_name, expires_at)
    VALUES (pg_temp.id('acc'), (pg_temp.unit('good')).id, 'otro', pg_temp.id('sup'), 'Sup', now() + interval '1 hour');
  RAISE EXCEPTION 'RU check failed: two live holds';
EXCEPTION WHEN unique_violation THEN NULL;
END $$;

-- Proposal: original price from the order, negotiated price and expenses; the new order is only linked, and can be corrected.
SELECT pg_temp.expect(pg_temp.propose('cob', 'good', 'ru-prop-0001', 95, '[{"concept":"flete de retorno","amount":12.5}]', NULL) ->> 'ok' = 'true', 'collections records prices');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-self', 95, '[]', 'good') ->> 'reason' = 'invalid_new_order', 'not itself');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-dead', 95, '[]', 'dead') ->> 'reason' = 'invalid_new_order', 'not a cancelled order');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-bad', 95, '[{"concept":"x","amount":-1}]', NULL) ->> 'denied' = '22023', 'negative expense');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-0002', 99, '[{"concept":"flete de retorno","amount":12.5},{"concept":"empaque","amount":3}]', 'new1') ->> 'ok' = 'true', 'linked');
SELECT pg_temp.expect((SELECT original_price = 120 AND negotiated_price = 99 AND expenses_total = 15.5 AND new_order_id = pg_temp.id('new1')
  FROM public.non_pickup_resale_proposals WHERE unit_id = (pg_temp.unit('good')).id AND version = 2), 'latest proposal');
SELECT pg_temp.expect((SELECT count(*) = 2 FROM public.non_pickup_resale_proposals WHERE unit_id = (pg_temp.unit('good')).id), 'both revisions kept');

-- Preparation of a resale: the original customer reappears, expenses, one read of the money; a proposal checks blockers again.
CREATE FUNCTION pg_temp.came_back(who TEXT, rkey TEXT, kind TEXT DEFAULT 'reappeared') RETURNS JSONB LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.record_non_pickup_customer_return(pg_temp.id('acc'), pg_temp.id(who), pg_temp.id('case_good'), rkey, kind, 'aviso sintetico');
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN RETURN jsonb_build_object('denied', SQLSTATE);
END $$;
CREATE FUNCTION pg_temp.spend(who TEXT, rkey TEXT, amount NUMERIC, ref TEXT, day DATE DEFAULT current_date - 1) RETURNS JSONB LANGUAGE plpgsql AS $$
BEGIN
  RETURN public.record_non_pickup_expense(pg_temp.id('acc'), pg_temp.id(who), pg_temp.id('case_good'), rkey, 'return_freight', amount, day, ref);
EXCEPTION WHEN insufficient_privilege OR invalid_parameter_value THEN RETURN jsonb_build_object('denied', SQLSTATE);
END $$;
CREATE FUNCTION pg_temp.ledger() RETURNS JSONB LANGUAGE sql AS $$
  SELECT public.get_non_pickup_case_ledger(pg_temp.id('acc'), pg_temp.id('sup'), pg_temp.id('case_good'))
$$;
SELECT pg_temp.expect(pg_temp.came_back('comm', 'ru-back-comm') ->> 'denied' = '42501', 'commercial cannot report it');
SELECT pg_temp.expect(pg_temp.came_back('cob', 'ru-back-0001') ->> 'ok' = 'true', 'collections reports the customer is back');
SELECT pg_temp.expect(pg_temp.came_back('cob', 'ru-back-0001') ->> 'replayed' = 'true', 'reported once');
SELECT pg_temp.expect(pg_temp.came_back('sup', 'ru-back-0002') ->> 'reason' = 'already_recorded', 'no second report while open');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-back', 80, '[]', NULL) -> 'blockers' ? 'original_customer_returned',
  'a unit already held takes no proposal once the customer is back');
SELECT pg_temp.expect(pg_temp.hold('logi', 'good', 'ru-rel-back', 'release') ->> 'status' = 'available', 'the hold can be released');
SELECT pg_temp.expect(pg_temp.hold('logi', 'good', 'ru-hold-back', 'reserve') -> 'blockers' ? 'original_customer_returned', 'and cannot be taken again');
SELECT pg_temp.expect(pg_temp.came_back('logi', 'ru-back-0003', 'dismissed') ->> 'reason' = 'supervisor_required', 'only the supervisor lifts it');
SELECT pg_temp.expect(pg_temp.came_back('sup', 'ru-back-0004', 'dismissed') ->> 'ok' = 'true', 'lifted with a reason');
SELECT pg_temp.expect(pg_temp.came_back('sup', 'ru-back-0005', 'dismissed') ->> 'reason' = 'nothing_to_dismiss', 'nothing left to lift');
SELECT pg_temp.expect(pg_temp.hold('logi', 'good', 'ru-hold-again', 'reserve') ->> 'status' = 'reserved', 'held again');
SELECT pg_temp.expect((SELECT string_agg(kind, ',' ORDER BY version) = 'reappeared,dismissed' FROM public.non_pickup_customer_returns), 'both kept');
-- the original customer picks up AFTER the hold: the proposal is refused (before this migration it was accepted)
SAVEPOINT after_pickup;
INSERT INTO public.order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name)
  VALUES (pg_temp.id('good'), pg_temp.id('acc'), now(), 'synthetic');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-gone', 80, '[]', NULL) -> 'blockers' ? 'original_pickup', 'no proposal after a pickup');
ROLLBACK TO SAVEPOINT after_pickup;

SELECT pg_temp.expect(pg_temp.spend('logi', 'ru-exp-0001', 12.5, 'boleta 001') ->> 'ok' = 'true', 'expense recorded');
SELECT pg_temp.expect(pg_temp.spend('logi', 'ru-exp-0001', 12.5, 'boleta 001') ->> 'replayed' = 'true', 'expense replay');
SELECT pg_temp.expect(pg_temp.spend('cob', 'ru-exp-0002', 12.5, 'BOLETA 001') ->> 'reason' = 'duplicate_expense', 'same receipt once');
SELECT pg_temp.expect(pg_temp.spend('sup', 'ru-exp-0003', 3, 'boleta 002', current_date + 2) ->> 'denied' = '22023', 'no future expense');
SELECT pg_temp.expect(pg_temp.spend('comm', 'ru-exp-0004', 3, 'boleta 003') ->> 'denied' = '42501', 'commercial records nothing');
SELECT pg_temp.expect(public.void_non_pickup_expense(pg_temp.id('acc'), pg_temp.id('logi'), (SELECT id FROM public.non_pickup_expenses), 'x') ->> 'reason' = 'supervisor_required',
  'only the supervisor voids');
SELECT pg_temp.expect((pg_temp.ledger() ->> 'expenses_total')::numeric = 12.5 AND pg_temp.ledger() ->> 'milestone' = 'abandonment_review'
  AND (pg_temp.ledger() ->> 'days_since_arrival')::integer >= 34 AND (pg_temp.ledger() ->> 'refunded')::numeric = 0, 'ledger keeps each kind apart');
SELECT pg_temp.expect(public.void_non_pickup_expense(pg_temp.id('acc'), pg_temp.id('sup'), (SELECT id FROM public.non_pickup_expenses), 'duplicado') ->> 'ok' = 'true', 'voided');
SELECT pg_temp.expect((pg_temp.ledger() ->> 'expenses_total')::numeric = 0 AND jsonb_array_length(pg_temp.ledger() -> 'expenses') = 1, 'voided stays visible');
DO $$
BEGIN
  BEGIN DELETE FROM public.non_pickup_expenses; RAISE EXCEPTION 'RU check failed: expense deleted';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN UPDATE public.non_pickup_customer_returns SET kind = 'dismissed'; RAISE EXCEPTION 'RU check failed: history rewritten';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;

-- Never a sale: authorization is always pending and the state cannot be written, not even by the owner of the tables.
SELECT pg_temp.expect(ARRAY['authorization_pending', 'legal_conditions_pending'] <@ b, 'authorization and legal conditions pending') FROM
  (SELECT blockers AS b FROM public.list_non_pickup_units(pg_temp.id('acc'), pg_temp.id('sup')) WHERE case_id = pg_temp.id('case_good')) x;
DO $$
BEGIN
  UPDATE public.non_pickup_recovered_units SET status = 'resold' WHERE case_id = pg_temp.id('case_good');
  RAISE EXCEPTION 'RU check failed: a sale was written';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END $$;

-- Release, and an expired hold can be replaced.
SELECT pg_temp.expect(pg_temp.hold('sup', 'good', 'ru-rel-0001', 'release') ->> 'status' = 'available', 'released');
SELECT pg_temp.expect(pg_temp.hold('sup', 'good', 'ru-hold-0004', 'reserve') ->> 'status' = 'reserved', 'held again');
UPDATE public.non_pickup_unit_reservations SET requested_at = now() - interval '3 days', expires_at = now() - interval '1 day' WHERE status = 'held';
SELECT pg_temp.expect((SELECT stage = 'available' AND held_for IS NULL FROM public.list_non_pickup_units(pg_temp.id('acc'), pg_temp.id('cob'))
  WHERE case_id = pg_temp.id('case_good')), 'expired hold shows available');
SELECT pg_temp.expect(pg_temp.propose('sup', 'good', 'ru-prop-expired', 99, '[]', NULL) ->> 'reason' = 'not_reserved', 'expired hold carries no proposal');
SELECT pg_temp.expect(pg_temp.hold('logi', 'good', 'ru-hold-0005', 'reserve') ->> 'status' = 'reserved', 'expired hold replaced');
SELECT pg_temp.expect((SELECT count(*) FILTER (WHERE status = 'held') = 1 AND count(*) FILTER (WHERE status = 'expired') = 1
  FROM public.non_pickup_unit_reservations), 'one live hold, the old one expired');

-- Tray and history.
SELECT pg_temp.expect((SELECT count(*) = 4 FROM public.list_non_pickup_units(pg_temp.id('acc'), pg_temp.id('logi'))), 'returned parcels only');
SELECT pg_temp.expect((SELECT bool_and(version = n) FROM (SELECT version, row_number() OVER (ORDER BY version) AS n
  FROM public.non_pickup_unit_events WHERE unit_id = (pg_temp.unit('good')).id) x), 'one event per version');
DO $$
BEGIN
  UPDATE public.non_pickup_unit_events SET reason = 'x';
  RAISE EXCEPTION 'RU check failed: history rewritten';
EXCEPTION WHEN insufficient_privilege THEN NULL;
END $$;

-- The original order keeps everything; nothing new was sold, paid or cancelled.
SELECT pg_temp.expect((SELECT price = 120 AND delivery_status = 'held' FROM public.order_confirmations WHERE id = pg_temp.id('good')), 'original untouched');
SELECT pg_temp.expect((SELECT count(*) = 1 FROM public.order_payments WHERE account_id = pg_temp.id('acc')), 'no payment created');
SELECT pg_temp.expect((SELECT count(*) = 7 FROM public.order_confirmations WHERE account_id = pg_temp.id('acc')), 'no order created');
SELECT pg_temp.expect((SELECT count(*) = 1 FROM public.order_cancellations WHERE account_id = pg_temp.id('acc')), 'no cancellation');

-- Grants and RLS.
SELECT pg_temp.expect(NOT has_table_privilege('service_role', 'public.non_pickup_recovered_units', 'UPDATE'), 'only the RPCs write');
SELECT pg_temp.expect(NOT has_function_privilege('authenticated', 'public.set_non_pickup_unit_reservation(uuid,uuid,uuid,text,integer,text,text,text,integer)', 'EXECUTE'), 'no browser rpc');
GRANT SELECT ON ru_ids TO authenticated;
CREATE FUNCTION pg_temp.visible(who TEXT) RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE n INTEGER;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', pg_temp.id(who), 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', pg_temp.id(who)::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.non_pickup_recovered_units;
  RESET ROLE;
  RETURN n;
END $$;
SELECT pg_temp.expect(pg_temp.visible('cob') = 4 AND pg_temp.visible('logi') = 4, 'the three areas read');
SELECT pg_temp.expect(pg_temp.visible('comm') = 0 AND pg_temp.visible('foreign') = 0, 'others read nothing');

\echo F3_RECOVERED_UNITS_PASS
ROLLBACK;
