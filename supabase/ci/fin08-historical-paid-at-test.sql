-- Behaviour test for 20270127000000_fin08_historical_paid_at (FIN-08). Run against a database with ALL migrations applied:
--   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/fin08-historical-paid-at-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE TEMP TABLE res (k text PRIMARY KEY, r jsonb);

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1;
  RAISE NOTICE 'PASS %', p_name;
END $$;

-- the SQLSTATE of a statement that must fail
CREATE FUNCTION pg_temp.sqlstate_of(p_sql text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE p_sql;
  RETURN 'no_error';
EXCEPTION WHEN OTHERS THEN
  RETURN SQLSTATE;
END $$;

DO $$
DECLARE kk text; u uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['sup','logi'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'f8-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  INSERT INTO ids SELECT 'acc', account_id FROM profiles WHERE user_id = pg_temp.uid('sup');
  UPDATE profiles SET account_id = pg_temp.uid('acc'), account_role = 'agent' WHERE user_id = pg_temp.uid('logi');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = pg_temp.uid('sup');
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = pg_temp.uid('logi');
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (pg_temp.uid('acc'), TRUE, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;
  -- payments BEFORE the orders, so every order gets its financial row
  INSERT INTO order_payment_settings (account_id, order_payments_enabled) VALUES (pg_temp.uid('acc'), TRUE);
  INSERT INTO order_shipment_settings (account_id, shalom_tracking_enabled) VALUES (pg_temp.uid('acc'), TRUE);
END $$;

CREATE FUNCTION pg_temp.mk_shipment(p_order text, p_logistic text, p_state text) RETURNS void LANGUAGE sql AS $$
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, destination_episode, destination_entered_at,
                               pickup_state, pickup_abandoned_at, created_by, next_poll_at)
  VALUES (pg_temp.uid(p_order), pg_temp.uid('acc'), '12345678', 'AB12', p_logistic, p_state,
          CASE WHEN p_logistic = 'at_destination' THEN 1 ELSE 0 END, CASE WHEN p_logistic = 'at_destination' THEN '2026-07-02T15:00:00Z'::timestamptz END,
          'none', NULL, pg_temp.uid('sup'), CASE WHEN p_state = 'active' THEN now() + interval '1 hour' END)
$$;

-- an order, its validated voucher, the confirmed money already in the ledger, the shipment and the ORIGINAL administrative closure
CREATE FUNCTION pg_temp.mk_closed(p_key text, p_price numeric, p_paid numeric, p_delivered boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE v_order uuid := gen_random_uuid(); v_contact uuid := gen_random_uuid(); v_conv uuid := gen_random_uuid(); v_msg uuid := gen_random_uuid(); v_doc uuid := gen_random_uuid();
BEGIN
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (v_contact, pg_temp.uid('sup'), pg_temp.uid('acc'), '5190' || floor(random() * 1e8)::bigint, 'F8 ' || p_key);
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (v_conv, pg_temp.uid('sup'), pg_temp.uid('acc'), v_contact);
  INSERT INTO order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (v_order, pg_temp.uid('acc'), v_conv, 'F8 ' || p_key, '900000000', 'Prod', 1, p_price, 'Lima', 'Seller', 'Seller', 'F8-' || p_key, 'held');
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (v_msg, v_conv, 'customer', 'text', 'synthetic');
  INSERT INTO ids VALUES (p_key, v_order);
  INSERT INTO order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by,
                               validated_by, validated_at, reviewed_data, version)
    VALUES (v_doc, pg_temp.uid('acc'), v_order, 'voucher', 'validated', 'direct', 'F8V-' || p_key,
            'account-' || pg_temp.uid('acc') || '/orders/x/vouchers/' || v_doc || '/v.pdf', 'v.pdf', 'application/pdf', 10, encode(sha256(convert_to(p_key, 'UTF8')), 'hex'),
            'upload', pg_temp.uid('sup'), pg_temp.uid('sup'), now(), '{}'::jsonb, 1);
  ALTER TABLE order_logistics DISABLE TRIGGER order_logistics_guard;
  INSERT INTO order_logistics (order_id, account_id, status, voucher_document_id, validated_at) VALUES (v_order, pg_temp.uid('acc'), 'voucher_validated', v_doc, now());
  ALTER TABLE order_logistics ENABLE TRIGGER order_logistics_guard;
  IF p_paid > 0 THEN
    INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by, registered_by_name, confirmed_by, confirmed_by_name, confirmed_at)
      VALUES (pg_temp.uid('acc'), v_order, 'F8P-' || p_key, p_paid, 'advance', now() - interval '3 days', 'confirmed', pg_temp.uid('sup'), 'QA', pg_temp.uid('sup'), 'QA', now() - interval '3 days');
    PERFORM public.order_payments_recalc(pg_temp.uid('acc'), v_order, now());
  END IF;
  IF p_delivered THEN PERFORM pg_temp.mk_shipment(p_key, 'delivered', 'delivered');
  ELSE PERFORM pg_temp.mk_shipment(p_key, 'at_destination', 'active');
  END IF;
  INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result) VALUES (v_order, pg_temp.uid('acc'), pg_temp.uid('sup'), 'QA', 'returned');
END $$;

SELECT pg_temp.mk_closed('a', 100, 40, TRUE);   -- delivered, partially paid   -> balance 60 'balance'
SELECT pg_temp.mk_closed('b', 50, 0, TRUE);     -- delivered, unpaid           -> balance 50 'full'
SELECT pg_temp.mk_closed('c', 30, 30, TRUE);    -- delivered, paid             -> no new payment
SELECT pg_temp.mk_closed('d', 80, 10, FALSE);   -- NOT delivered               -> held for a separate review
SELECT pg_temp.mk_closed('e', 70, 20, TRUE);    -- stale expectation
SELECT pg_temp.mk_closed('h', 90, 0, TRUE);     -- delivered with a payment under review
INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by, registered_by_name)
  VALUES (pg_temp.uid('acc'), pg_temp.uid('h'), 'F8P-h', 10, 'advance', now(), 'recorded', pg_temp.uid('sup'), 'QA');

-- facts exactly as the dry-run would compute them, before the role switch
CREATE FUNCTION pg_temp.facts(p_key text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE r jsonb; v_acc uuid := pg_temp.uid('acc'); v_order uuid := pg_temp.uid(p_key);
BEGIN
  SET LOCAL ROLE service_role;
  r := public.fin08_historical_facts(v_acc, v_order);
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.open_run(p_actor text, p_ref text, p_name text) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE v_run uuid; v_acc uuid := pg_temp.uid('acc'); v_actor uuid := pg_temp.uid(p_actor);
BEGIN
  SET LOCAL ROLE service_role;
  v_run := public.fin08_open_reconciliation_run(v_acc, v_actor, repeat('a', 64), repeat('b', 64), now(), p_ref);
  RESET ROLE;
  INSERT INTO ids VALUES (p_name, v_run);
  RETURN v_run;
END $$;

CREATE FUNCTION pg_temp.rec(p_key text, p_run text, p_hash text DEFAULT NULL, p_total text DEFAULT NULL, p_actor text DEFAULT 'sup') RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE f jsonb := pg_temp.facts(p_key); r jsonb; v_acc uuid := pg_temp.uid('acc'); v_actor uuid := pg_temp.uid(p_actor); v_order uuid := pg_temp.uid(p_key); v_run uuid := pg_temp.uid(p_run);
BEGIN
  SET LOCAL ROLE service_role;
  r := public.fin08_reconcile_historical_order(v_acc, v_actor, v_order, v_run, (f->>'closed_at')::timestamptz,
                                              COALESCE(p_total, f->>'total'), COALESCE(p_hash, f->>'ledger_hash'));
  RESET ROLE;
  RETURN r;
END $$;

-- ===== facts / holds =====
SELECT pg_temp.expect('a: no blockers', (pg_temp.facts('a')->'blockers')::text, '[]');
SELECT pg_temp.expect('a: balance 60.00', pg_temp.facts('a')->>'balance', '60.00');
SELECT pg_temp.expect('d: held for physical delivery review', (pg_temp.facts('d')->'blockers')::text, '["no_physical_delivery_review"]');
SELECT pg_temp.expect('h: payment under review', (pg_temp.facts('h')->'blockers')::text, '["payment_under_review"]');

-- ===== permissions and attestation =====
SELECT pg_temp.expect('the PEN attestation is required', pg_temp.sqlstate_of($q$ SELECT pg_temp.open_run('sup', 'x', 'run_bad') $q$), '22023');
SELECT pg_temp.expect('a non-supervisor cannot open a run', pg_temp.sqlstate_of($q$ SELECT pg_temp.open_run('logi', 'ACTA-PEN-2026-12-12', 'run_bad2') $q$), '42501');
SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run1');
SELECT pg_temp.expect('authenticated cannot execute the reconciliation',
  pg_temp.sqlstate_of(format($q$ SET LOCAL ROLE authenticated; SELECT public.fin08_reconcile_historical_order(%L::uuid, %L::uuid, %L::uuid, %L::uuid, now(), '1', 'x') $q$,
                             pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('a'), pg_temp.uid('run1'))), '42501');
RESET ROLE;
SELECT pg_temp.expect('a non-supervisor cannot reconcile', pg_temp.sqlstate_of($q$ SELECT pg_temp.rec('a', 'run1', NULL, NULL, 'logi') $q$), '42501');

-- ===== the reconciliation =====
SELECT pg_temp.expect('a: reconciled', pg_temp.rec('a', 'run1')->>'outcome', 'reconciled');
SELECT pg_temp.expect('a: one historical payment of 60.00 (balance)',
  (SELECT count(*) || '|' || min(amount) || '|' || min(kind) FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), '1|60.00|balance');
SELECT pg_temp.expect('a: the date is UNKNOWN, nothing invented',
  (SELECT (paid_at IS NULL) || '|' || paid_at_precision || '|' || (method IS NULL) || '|' || (operation_number IS NULL) || '|' || (evidence_document_id IS NULL) || '|' || status
     FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), 'true|unknown|true|true|true|confirmed');
SELECT pg_temp.expect('a: the original closure is referenced',
  (SELECT (p.historical_closure_at = c.closed_at) FROM order_payments p JOIN order_admin_closures c ON c.order_id = p.order_id WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close')::text, 'true');
SELECT pg_temp.expect('a: financially paid, historical origin, system paid_at set',
  (SELECT financial_status || '|' || paid_confirmed || '|' || financial_origin || '|' || (paid_at IS NOT NULL) FROM order_financials WHERE order_id = pg_temp.uid('a')), 'paid|100.00|historical_formal_close|true');
SELECT pg_temp.expect('a: three audit events',
  (SELECT string_agg(event_type, ',' ORDER BY event_type) FROM order_payment_events WHERE order_id = pg_temp.uid('a') AND event_type IN ('payment_registered', 'payment_confirmed', 'historical_reconciled')
     AND (detail->>'run' IS NOT NULL OR event_type = 'payment_confirmed')), 'historical_reconciled,payment_confirmed,payment_registered');
SELECT pg_temp.expect('a: NO finalization, NO routing', (SELECT count(*) FROM order_finalizations WHERE order_id = pg_temp.uid('a'))::text, '0');
SELECT pg_temp.expect('a: the evaluation skips a historical order', public.order_payments_evaluate_finalization(pg_temp.uid('acc'), pg_temp.uid('a'), pg_temp.uid('sup'), 'QA', now()), 'historical_skip');
SELECT pg_temp.expect('a: the shipment is untouched',
  (SELECT tracking_state || '|' || logistic_status || '|' || (next_poll_at IS NULL) FROM order_shipments WHERE order_id = pg_temp.uid('a')), 'delivered|delivered|true');
SELECT pg_temp.expect('a: the run item keeps the before image', (SELECT (before_image->>'balance') || '|' || outcome FROM fin08_reconciliation_items WHERE order_id = pg_temp.uid('a')), '60.00|reconciled');

SELECT pg_temp.expect('b: reconciled', pg_temp.rec('b', 'run1')->>'outcome', 'reconciled');
SELECT pg_temp.expect('b: one historical payment of 50.00 (full)', (SELECT count(*) || '|' || min(amount) || '|' || min(kind) FROM order_payments WHERE order_id = pg_temp.uid('b') AND source = 'historical_formal_close'), '1|50.00|full');
SELECT pg_temp.expect('c: already paid, no new payment', pg_temp.rec('c', 'run1')->>'outcome', 'no_new_payment');
SELECT pg_temp.expect('c: no payment row added', (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('c'))::text, '1');
SELECT pg_temp.expect('d: held, nothing written', pg_temp.rec('d', 'run1')->>'outcome', 'skipped_held');
SELECT pg_temp.expect('d: untouched', (SELECT count(*) || '|' || (SELECT financial_status || financial_origin FROM order_financials WHERE order_id = pg_temp.uid('d')) FROM order_payments WHERE order_id = pg_temp.uid('d')), '1|partially_paidnormal');
SELECT pg_temp.expect('h: held (payment under review)', pg_temp.rec('h', 'run1')->>'outcome', 'skipped_held');
SELECT pg_temp.expect('e: a changed ledger / total is not trusted', pg_temp.rec('e', 'run1', repeat('0', 64))->>'outcome', 'skipped_changed');
SELECT pg_temp.expect('e: nothing written', (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('e') AND source = 'historical_formal_close')::text, '0');

-- ===== idempotency =====
SELECT pg_temp.expect('a: same run again is a replay', pg_temp.rec('a', 'run1')->>'changed', 'false');
SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run2');
SELECT pg_temp.expect('a: a later run sees it already reconciled', pg_temp.rec('a', 'run2')->>'outcome', 'already_reconciled');
SELECT pg_temp.expect('a: still ONE historical payment', (SELECT count(*) FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close')::text, '1');
SELECT pg_temp.expect('one live historical payment per order (unique index)',
  pg_temp.sqlstate_of(format($q$ INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, paid_at_precision, status, source, registered_by, registered_by_name,
     confirmed_at, historical_closure_at, reconciliation_run_id) VALUES (%L, %L, 'dup', 1, 'balance', NULL, 'unknown', 'confirmed', 'historical_formal_close', %L, 'QA', now(), now(), %L) $q$,
     pg_temp.uid('acc'), pg_temp.uid('a'), pg_temp.uid('sup'), pg_temp.uid('run1'))), '23505');

-- ===== the normal path and the table shape =====
SELECT pg_temp.expect('the normal RPC still rejects a NULL paid_at',
  pg_temp.sqlstate_of(format($q$ SET LOCAL ROLE service_role; SELECT public.register_order_payment(%L::uuid, %L::uuid, %L::uuid, 'k1', '10', 'advance', NULL, NULL, NULL, NULL, NULL, 'manual', now()) $q$,
     pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('d'))), '22023');
RESET ROLE;
SELECT pg_temp.expect('a NULL paid_at is refused for a manual payment',
  pg_temp.sqlstate_of(format($q$ INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, registered_by, registered_by_name) VALUES (%L, %L, 'nul1', 1, 'advance', NULL, 'recorded', %L, 'QA') $q$,
     pg_temp.uid('acc'), pg_temp.uid('d'), pg_temp.uid('sup'))), '23514');
SELECT pg_temp.expect('the historical source cannot carry a date',
  pg_temp.sqlstate_of(format($q$ INSERT INTO order_payments (account_id, order_id, request_key, amount, kind, paid_at, status, source, registered_by, registered_by_name) VALUES (%L, %L, 'nul2', 1, 'advance', now(), 'recorded', 'historical_formal_close', %L, 'QA') $q$,
     pg_temp.uid('acc'), pg_temp.uid('d'), pg_temp.uid('sup'))), '23514');
SELECT pg_temp.expect('the historical payment columns are immutable',
  pg_temp.sqlstate_of(format($q$ UPDATE order_payments SET paid_at_precision = 'exact', paid_at = now() WHERE order_id = %L AND source = 'historical_formal_close' $q$, pg_temp.uid('a'))), '42501');

-- ===== a date verified later (append-only) =====
SELECT pg_temp.expect('a non-historical payment takes no later date',
  (SELECT public.fin08_record_historical_paid_date(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, now() - interval '2 days', NULL, 'x')->>'reason' FROM order_payments p WHERE p.order_id = pg_temp.uid('c') LIMIT 1), 'not_historical');
SELECT pg_temp.expect('a verified date is recorded once',
  (SELECT (public.fin08_record_historical_paid_date(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, now() - interval '2 days', NULL, 'verified by the owner')->>'changed') FROM order_payments p WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close'), 'true');
SELECT pg_temp.expect('again: no change',
  (SELECT (public.fin08_record_historical_paid_date(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, now() - interval '1 day', NULL, 'again')->>'changed') FROM order_payments p WHERE p.order_id = pg_temp.uid('a') AND p.source = 'historical_formal_close'), 'false');
SELECT pg_temp.expect('the payment row still has no date', (SELECT (paid_at IS NULL)::text FROM order_payments WHERE order_id = pg_temp.uid('a') AND source = 'historical_formal_close'), 'true');
SELECT pg_temp.expect('the dates table is append-only', pg_temp.sqlstate_of($q$ UPDATE order_payment_historical_dates SET note = 'x' $q$), '42501');

-- ===== undo: the existing void, supervisor =====
SELECT pg_temp.expect('b: void of the historical payment',
  (SELECT public.void_order_payment(pg_temp.uid('acc'), pg_temp.uid('sup'), p.id, NULL, 'qa undo', now())->>'financial_status' FROM order_payments p WHERE p.order_id = pg_temp.uid('b') AND p.source = 'historical_formal_close'), 'unpaid');
SELECT pg_temp.expect('b: origin back to normal, no paid_at', (SELECT financial_origin || '|' || (paid_at IS NULL) FROM order_financials WHERE order_id = pg_temp.uid('b')), 'normal|true');
SELECT pg_temp.open_run('sup', 'ACTA-PEN-2026-12-12', 'run3');
-- a void after the closure is a post-close financial change: it is NEVER corrected automatically, a person reviews it
SELECT pg_temp.expect('b: after a void it is HELD, not corrected automatically', pg_temp.rec('b', 'run3')->>'outcome', 'skipped_held');
SELECT pg_temp.expect('b: held for the post-close change', (SELECT blockers::text FROM fin08_reconciliation_items WHERE order_id = pg_temp.uid('b') AND run_id = pg_temp.uid('run3')), '{post_close_financial_change}');

-- ===== run lifecycle =====
SELECT pg_temp.expect('run1 totals',
  (SELECT string_agg(key || '=' || value, ',' ORDER BY key) FROM jsonb_each_text((SELECT public.fin08_close_reconciliation_run(pg_temp.uid('acc'), pg_temp.uid('sup'), pg_temp.uid('run1'))))),
  'no_new_payment=1,reconciled=2,skipped_changed=1,skipped_held=2');
SELECT pg_temp.expect('a closed run takes no more orders', pg_temp.sqlstate_of($q$ SELECT pg_temp.rec('e', 'run1') $q$), '22023');
SELECT pg_temp.expect('the items are append-only', pg_temp.sqlstate_of($q$ DELETE FROM fin08_reconciliation_items $q$), '42501');

SELECT 'ALL ' || n || ' CHECKS PASSED' FROM counted;
ROLLBACK;
