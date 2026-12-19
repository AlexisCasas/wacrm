-- Sales snapshot (20270208000000). One transaction ending in ROLLBACK, synthetic data only.
BEGIN;
DO $$
DECLARE u uuid := gen_random_uuid(); acc uuid; dest uuid; a uuid; b uuid; h uuid; s record; before_order text; r text; failed boolean;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'snap-qa@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;

  -- 1. header first, lines afterwards (as create_order_confirmation does): the snapshot is taken with both
  INSERT INTO order_confirmations (account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (acc, 'Cliente QA', '900000000', E'1 x P1\n1 x P2', 2, 90, 'Lima', 'Seller', 'Seller', 'SNAP-A', 'held') RETURNING id INTO a;
  INSERT INTO order_confirmation_items (order_id, account_id, line_number, product_name, quantity, unit_price) VALUES (a, acc, 1, 'P1', 1, 40), (a, acc, 2, 'P2', 1, 50);
  INSERT INTO order_confirmations (account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (acc, 'Cliente QA', '900000000', 'Guitarra QA', 1, 180, 'Lima', 'Seller', 'Seller', 'SNAP-B', 'held') RETURNING id INTO b;
  SET CONSTRAINTS order_sheet_snapshot_capture IMMEDIATE;
  SELECT * INTO s FROM order_sheet_snapshots WHERE order_id = a;
  IF s.source <> 'confirmation' OR jsonb_array_length(s.items) <> 2 OR (s.order_data->>'price')::numeric <> 90 THEN RAISE EXCEPTION 'lines not captured'; END IF;
  SELECT * INTO s FROM order_sheet_snapshots WHERE order_id = b;
  IF jsonb_array_length(s.items) <> 0 OR s.order_data->>'product' <> 'Guitarra QA' THEN RAISE EXCEPTION 'header not captured'; END IF;

  -- 2. immutable, and the worker can only read it
  failed := FALSE;
  BEGIN UPDATE order_sheet_snapshots SET items = '[]' WHERE order_id = a; EXCEPTION WHEN OTHERS THEN failed := TRUE; END;
  IF NOT failed THEN RAISE EXCEPTION 'snapshot was updated'; END IF;
  IF has_table_privilege('service_role', 'order_sheet_snapshots', 'INSERT') OR has_table_privilege('service_role', 'order_sheet_snapshots', 'UPDATE')
     OR has_table_privilege('service_role', 'order_sheet_snapshots', 'DELETE') OR NOT has_table_privilege('service_role', 'order_sheet_snapshots', 'SELECT')
     OR has_table_privilege('authenticated', 'order_sheet_snapshots', 'SELECT')
     OR has_function_privilege('service_role', 'order_sheet_snapshot_historical(uuid)', 'EXECUTE') THEN RAISE EXCEPTION 'wrong privileges'; END IF;

  -- 3. a later edit does not reach the snapshot
  PERFORM set_config('app.edit_order', 'on', TRUE); PERFORM set_config('app.correct_order_total', 'on', TRUE);
  UPDATE order_confirmations SET product = E'1 x Guitarra QA, rojo\n1 x correa', quantity = 2, price = 190 WHERE id = b;
  PERFORM set_config('app.edit_order', 'off', TRUE); PERFORM set_config('app.correct_order_total', 'off', TRUE);
  IF (SELECT order_data->>'product' FROM order_sheet_snapshots WHERE order_id = b) <> 'Guitarra QA' THEN RAISE EXCEPTION 'snapshot followed the edit'; END IF;

  -- 4. historical order (confirmed before the snapshot existed, edited, then exported)
  ALTER TABLE order_confirmations DISABLE TRIGGER order_sheet_snapshot_capture;
  INSERT INTO order_confirmations (account_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (acc, 'Cliente QA', '900000000', E'1 x Guitarra QA\n1 x correa', 2, 190, 'Cusco', 'Seller', 'Seller', 'SNAP-H', 'held') RETURNING id INTO h;
  ALTER TABLE order_confirmations ENABLE TRIGGER order_sheet_snapshot_capture;
  INSERT INTO order_confirmation_items (order_id, account_id, line_number, product_name, quantity, unit_price) VALUES (h, acc, 1, 'Guitarra QA', 1, 170), (h, acc, 2, 'correa', 1, 20);
  INSERT INTO order_edits (account_id, order_id, actor_user_id, actor_name, reason, changes) VALUES (acc, h, u, 'QA', 'qa',
    '{"product":{"old":"Guitarra QA","new":"x"},"quantity":{"old":1,"new":2},"total":{"old":180,"new":190},"items":{"old":[],"new":[]}}');
  INSERT INTO order_total_corrections (account_id, order_id, old_total, new_total, reason, actor_user_id) VALUES (acc, h, 180, 190, 'qa', u);
  INSERT INTO order_sheet_destinations (account_id, spreadsheet_id) VALUES (acc, repeat('Q', 30));
  failed := FALSE;
  BEGIN PERFORM order_sheet_snapshot_historical(h); EXCEPTION WHEN OTHERS THEN failed := TRUE; END;
  IF NOT failed THEN RAISE EXCEPTION 'accepted an order that was never exported'; END IF;
  INSERT INTO order_sheet_exports (order_id, account_id, status, exported_lines, exported_units, exported_total, exported_at)
    VALUES (h, acc, 'exported', 2, 2, 190, now() + interval '1 minute');
  SELECT md5(o::text) INTO before_order FROM order_confirmations o WHERE id = h;
  -- the confirmed product must be a catalogue name: refused until it is, nothing written
  failed := FALSE;
  BEGIN PERFORM order_sheet_snapshot_historical(h); EXCEPTION WHEN OTHERS THEN failed := SQLERRM = 'product_not_in_catalogue'; END;
  IF NOT failed OR EXISTS (SELECT 1 FROM order_sheet_snapshots WHERE order_id = h) THEN RAISE EXCEPTION 'accepted a product outside the catalogue'; END IF;
  INSERT INTO audio_guide_products (account_id, product_key, display_name) VALUES (acc, 'guitarra qa', 'Guitarra QA');
  r := order_sheet_snapshot_historical(h);
  IF r <> 'snapshot_created' OR order_sheet_snapshot_historical(h) <> 'already_has_snapshot' THEN RAISE EXCEPTION 'not idempotent: %', r; END IF;
  SELECT * INTO s FROM order_sheet_snapshots WHERE order_id = h;
  IF s.order_data->>'product' <> 'Guitarra QA' OR (s.order_data->>'quantity')::int <> 1 OR (s.order_data->>'price')::numeric <> 180
     OR s.order_data->>'destination' <> 'Cusco' OR jsonb_array_length(s.items) <> 0 THEN RAISE EXCEPTION 'wrong historical values: %', s.order_data; END IF;
  IF (SELECT exported_lines || ':' || exported_units || ':' || exported_total FROM order_sheet_exports WHERE order_id = h) <> '1:1:180.00' THEN RAISE EXCEPTION 'outbox not aligned'; END IF;
  IF (SELECT count(*) FROM order_sheet_events WHERE order_id = h AND event = 'historical_correction') <> 1 THEN RAISE EXCEPTION 'no audit event'; END IF;
  IF (SELECT md5(o::text) FROM order_confirmations o WHERE id = h) <> before_order OR (SELECT count(*) FROM order_confirmation_items WHERE order_id = h) <> 2
    THEN RAISE EXCEPTION 'operational data changed'; END IF;

  -- 5. deleting the order takes its snapshot with it
  DELETE FROM order_confirmations WHERE id = a;
  IF EXISTS (SELECT 1 FROM order_sheet_snapshots WHERE order_id = a) THEN RAISE EXCEPTION 'orphan snapshot'; END IF;
  RAISE NOTICE 'ORDER_SHEET_SNAPSHOT_SQL: ALL PASS';
END $$;
ROLLBACK;
