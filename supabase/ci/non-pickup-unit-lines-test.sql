-- 20270112000000: a returned parcel with several products is inspected, held and proposed piece by piece. Synthetic data, ROLLBACK.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ru_ids (k TEXT PRIMARY KEY, v UUID NOT NULL);
CREATE FUNCTION pg_temp.id(name TEXT) RETURNS UUID LANGUAGE sql AS $$ SELECT v FROM ru_ids WHERE k = name $$;
CREATE FUNCTION pg_temp.expect(ok BOOLEAN, label TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
  IF ok IS NOT TRUE THEN RAISE EXCEPTION 'RU lines check failed: %', label; END IF;
END $$;

DO $$
DECLARE k TEXT; u UUID;
BEGIN
  FOREACH k IN ARRAY ARRAY['sup', 'logi', 'cob', 'comm', 'foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'rul-' || k || '@example.invalid');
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

-- One returned parcel with two lines (2 x A at 30, 1 x B at 50) and one new order to propose a piece to.
DO $$
DECLARE v_order UUID := gen_random_uuid(); v_new UUID := gen_random_uuid(); v_contact UUID := gen_random_uuid(); v_conv UUID := gen_random_uuid();
        v_case UUID := gen_random_uuid(); v_receipt UUID := gen_random_uuid();
BEGIN
  INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.id('sup'), pg_temp.id('acc'), '51999440100', 'RU lines synthetic');
  INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.id('sup'), pg_temp.id('acc'), v_contact);
  INSERT INTO public.order_confirmations
    (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.id('acc'), v_conv, 'Cliente lineas', '900000000', 'Producto A y B', 3, 110, 'Lima', 'V', 'V', 'RUL-order', 'held'),
           (v_new, pg_temp.id('acc'), v_conv, 'Cliente nuevo', '900000000', 'Producto A', 1, 25, 'Lima', 'V', 'V', 'RUL-new', 'held');
  INSERT INTO public.order_confirmation_items (order_id, account_id, line_number, product_name, quantity, unit_price)
    VALUES (v_order, pg_temp.id('acc'), 1, 'Producto A', 2, 30), (v_order, pg_temp.id('acc'), 2, 'Producto B', 1, 50);
  INSERT INTO public.non_pickup_cases (id, account_id, order_id, guide_hash, guide_masked, arrival_date, arrival_basis, management_status)
    VALUES (v_case, pg_temp.id('acc'), v_order, 'h-lines', '***1', current_date - 35, 'calendar_date', 'returned');
  INSERT INTO public.non_pickup_return_receipts
    (id, account_id, case_id, order_id, storage_path, sha256, mime_type, size_bytes, parcel_condition, received_by, received_by_name)
    VALUES (v_receipt, pg_temp.id('acc'), v_case, v_order,
            'account-' || pg_temp.id('acc') || '/orders/' || v_order || '/return-receipts/' || v_receipt || '/r.png',
            repeat('a', 64), 'image/png', 10, 'intact', pg_temp.id('logi'), 'Logi');
  INSERT INTO ru_ids VALUES ('order', v_order), ('new', v_new), ('case', v_case);
  INSERT INTO public.non_pickup_unit_settings (account_id, enabled) VALUES (pg_temp.id('acc'), TRUE);
END $$;

CREATE FUNCTION pg_temp.verify(rkey TEXT, line INTEGER, item INTEGER, cond TEXT DEFAULT 'intact', ver INTEGER DEFAULT 0) RETURNS JSONB LANGUAGE sql AS $$
  SELECT public.verify_non_pickup_unit(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('case'), rkey, ver, TRUE, cond, 'revision sintetica', line, item)
$$;
CREATE FUNCTION pg_temp.piece(line INTEGER, item INTEGER) RETURNS UUID LANGUAGE sql AS $$
  SELECT id FROM public.non_pickup_recovered_units WHERE case_id = pg_temp.id('case') AND line_number = line AND item_index = item
$$;
CREATE FUNCTION pg_temp.hold(rkey TEXT, line INTEGER, item INTEGER) RETURNS JSONB LANGUAGE sql AS $$
  SELECT public.set_non_pickup_unit_reservation(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.piece(line, item), rkey, 1, 'reserve', 'interesado', 'Cliente nuevo', 24)
$$;
CREATE FUNCTION pg_temp.rows() RETURNS TEXT LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(':', line_number, item_index, stage, pending_units, original_price::numeric(12,2)), ' ' ORDER BY line_number, item_index)
    FROM public.list_non_pickup_units(pg_temp.id('acc'), pg_temp.id('logi'))
$$;

SELECT pg_temp.expect(pg_temp.rows() = '1:1:returned:2:30.00 2:1:returned:1:50.00', 'one pending row per line: ' || pg_temp.rows());
SELECT pg_temp.expect(
  (public.verify_non_pickup_unit(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.id('case'), 'rul-none-0001', 0, TRUE, 'intact', 'x') ->> 'reason') = 'unit_required',
  'with several pieces the piece must be named');
SELECT pg_temp.expect(pg_temp.verify('rul-bad-00001', 1, 3) ->> 'reason' = 'invalid_unit', 'no third piece of line 1');
SELECT pg_temp.expect(pg_temp.verify('rul-bad-00002', 3, 1) ->> 'reason' = 'invalid_unit', 'no third line');
SELECT pg_temp.expect(pg_temp.verify('rul-a1-000001', 1, 1) ->> 'status' = 'available', 'A1 intact');
SELECT pg_temp.expect(pg_temp.verify('rul-a1-000001', 1, 1) ->> 'replayed' = 'true', 'A1 retry is the same verification');
SELECT pg_temp.expect(pg_temp.verify('rul-a2-000001', 1, 2, 'damaged') ->> 'status' = 'not_available', 'A2 damaged does not block the others');
SELECT pg_temp.expect(pg_temp.verify('rul-b1-000001', 2, 1) ->> 'status' = 'available', 'B1 intact');
SELECT pg_temp.expect(pg_temp.rows() = '1:1:available:0:30.00 1:2:not_available:0:30.00 2:1:available:0:50.00', 'three pieces: ' || pg_temp.rows());
SELECT pg_temp.expect(pg_temp.hold('rul-hold-a1-1', 1, 1) ->> 'status' = 'reserved', 'A1 held');
SELECT pg_temp.expect(pg_temp.hold('rul-hold-a1-2', 1, 1) ->> 'reason' = 'stale_version', 'A1 cannot be held twice');
SELECT pg_temp.expect(pg_temp.hold('rul-hold-b1-1', 2, 1) ->> 'status' = 'reserved', 'B1 held on its own');
SELECT pg_temp.expect(pg_temp.hold('rul-hold-a2-1', 1, 2) ->> 'reason' = 'blocked', 'a damaged piece cannot be held');
SELECT pg_temp.expect((public.save_non_pickup_resale_proposal(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.piece(1, 1), 'rul-prop-a1-1', 2, 25,
  '[]'::jsonb, pg_temp.id('new'), 'propuesta') ->> 'ok') = 'true', 'proposal for A1 linked to a new order');
SELECT pg_temp.expect((SELECT original_price = 30 AND negotiated_price = 25 AND original_order_id = pg_temp.id('order') AND new_order_id = pg_temp.id('new')
  FROM public.non_pickup_resale_proposals WHERE unit_id = pg_temp.piece(1, 1)), 'the piece price, both orders apart');
SELECT pg_temp.expect((public.save_non_pickup_resale_proposal(pg_temp.id('acc'), pg_temp.id('logi'), pg_temp.piece(2, 1), 'rul-prop-b1-1', 2, 45,
  '[]'::jsonb, pg_temp.id('new'), 'propuesta') ->> 'reason') = 'invalid_new_order', 'a new order is not used for two pieces');
DO $$
BEGIN
  BEGIN
    UPDATE public.non_pickup_recovered_units SET status = 'resold' WHERE id = pg_temp.piece(1, 1);
    RAISE EXCEPTION 'RU lines check failed: sold';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
SELECT pg_temp.expect((SELECT quantity = 3 AND price = 110 FROM public.order_confirmations WHERE id = pg_temp.id('order')), 'the original order is untouched');
-- another account and the browser's own role get nothing
SELECT pg_temp.expect(NOT has_function_privilege('authenticated', 'public.verify_non_pickup_unit(uuid,uuid,uuid,text,integer,boolean,text,text,integer,integer)', 'EXECUTE'),
  'people cannot call the verification directly');
SELECT pg_temp.expect(NOT has_function_privilege('service_role', 'public.non_pickup_order_lines(uuid,uuid)', 'EXECUTE'), 'the line reader is internal');
CREATE FUNCTION pg_temp.seen_by(who UUID) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE n BIGINT;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', who, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', who::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.non_pickup_recovered_units;
  RESET ROLE;
  RETURN n;
END $$;
SELECT pg_temp.expect(pg_temp.seen_by(pg_temp.id('logi')) = 3, 'Logistics of the account reads its three pieces');
SELECT pg_temp.expect(pg_temp.seen_by(pg_temp.id('foreign')) = 0, 'another account reads none');
SELECT 'NON_PICKUP_UNIT_LINES=PASS';
ROLLBACK;
