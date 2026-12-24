-- CALL-ROUTE-01: which profile receives an incoming call. Synthetic data, one transaction, rolled back. No Meta, no real calls.
BEGIN;
CREATE FUNCTION pg_temp.expect(label text, got text, want text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF got IS DISTINCT FROM want THEN RAISE EXCEPTION 'CALL_ROUTE_01 FAIL [%]: got % want %', label, got, want; END IF;
END $$;
CREATE FUNCTION pg_temp.order_(a uuid, c uuid) RETURNS uuid LANGUAGE plpgsql AS $$
DECLARE o uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.order_confirmations (id, account_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (o, a, c, 'T', '900000000', 'Sintetico', 1, 10, 'Lima', 'V', 'V', 'rk-' || o, 'held');
  RETURN o;
END $$;
CREATE FUNCTION pg_temp.cancel(a uuid, o uuid, u uuid) RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.order_cancellations (account_id, order_id, reason, actor_user_id, actor_name, paid_confirmed, refund_required)
    VALUES (a, o, 'synthetic', u, 'QA', 0, false)
$$;
-- One Meta event; p_n makes the event key (the same n = a retry of the same event).
CREATE FUNCTION pg_temp.event(a uuid, p_call text, p_n int, p_phone text, p_direction text DEFAULT 'USER_INITIATED', p_state text DEFAULT 'offered', p_event text DEFAULT 'connect')
RETURNS boolean LANGUAGE sql AS $$
  SELECT public.whatsapp_call_event_apply(a, '740434745820831', p_call, md5(a::text || p_call || p_n) || md5(p_call || p_n), p_event, 1800000000 + p_n,
    p_direction, p_phone, p_phone, NULL, NULL, 'Synthetic', p_state, NULL, NULL, NULL, NULL, NULL, NULL)
$$;
CREATE FUNCTION pg_temp.route(a uuid, p_call text) RETURNS text LANGUAGE sql AS $$
  SELECT coalesce(inbound_route, '-') || '/' || coalesce(inbound_route_reason, '-') FROM public.whatsapp_call_sessions WHERE account_id = a AND call_id = p_call
$$;

-- Temporary read access of the routed profile. Each probe runs as that signed-in user, under row security.
-- A clean CI database has no table grants for these; give them inside this rolled-back transaction so that row security is what decides.
GRANT SELECT, UPDATE ON public.conversations, public.messages TO authenticated;
CREATE FUNCTION pg_temp.sees(u uuid, q text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', u::text, TRUE);
  SET LOCAL ROLE authenticated;
  EXECUTE q INTO n;
  RESET ROLE;
  RETURN n::text;
END $$;

DO $$
DECLARE com uuid := gen_random_uuid(); logi uuid := gen_random_uuid(); own uuid := gen_random_uuid(); acc uuid;
        contact uuid := gen_random_uuid(); conv uuid := gen_random_uuid(); msg uuid := gen_random_uuid();
        chats text; msgs text; edits text;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (own, 'view-o@example.invalid'), (com, 'view-c@example.invalid'), (logi, 'view-l@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = own;
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (com, logi);
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = com;
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id = logi;
  INSERT INTO order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) VALUES (acc, true, true)
    ON CONFLICT (account_id) DO UPDATE SET confirm_enabled = true, logistics_mvp_enabled = true;
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (contact, own, acc, '51900000201', 'V');
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (conv, own, acc, contact);
  INSERT INTO messages (id, conversation_id, sender_type, content_type, content_text) VALUES (msg, conv, 'customer', 'text', 'synthetic');
  chats := format('SELECT count(*) FROM public.conversations WHERE id = %L', conv);
  msgs := format('SELECT count(*) FROM public.messages WHERE conversation_id = %L', conv);
  edits := format('WITH x AS (UPDATE public.conversations SET updated_at = now() WHERE id = %L RETURNING 1) SELECT count(*) FROM x', conv);

  -- no routing row = commercial stage, so Logistics cannot open this chat on its own
  PERFORM pg_temp.expect('before the call', pg_temp.sees(logi, chats) || pg_temp.sees(logi, msgs), '00');

  -- a live call routed to Logistics (the association that fills conversation_id is covered elsewhere)
  INSERT INTO whatsapp_call_sessions (account_id, phone_number_id, call_id, direction, contact_id, customer_phone, conversation_id, state)
    VALUES (acc, '740434745820831', 'wacid.view', 'USER_INITIATED', contact, '51900000201', conv, 'offered');
  PERFORM pg_temp.expect('no order routes to commercial', (SELECT inbound_route FROM whatsapp_call_sessions WHERE call_id = 'wacid.view'), 'commercial');
  DELETE FROM whatsapp_call_sessions WHERE call_id = 'wacid.view';
  PERFORM pg_temp.order_(acc, contact);
  INSERT INTO whatsapp_call_sessions (account_id, phone_number_id, call_id, direction, contact_id, customer_phone, conversation_id, state)
    VALUES (acc, '740434745820831', 'wacid.view', 'USER_INITIATED', contact, '51900000201', conv, 'offered');
  PERFORM pg_temp.expect('recipient reads the chat', pg_temp.sees(logi, chats) || pg_temp.sees(logi, msgs), '11');
  PERFORM pg_temp.expect('recipient cannot write it', pg_temp.sees(logi, edits), '0');
  PERFORM pg_temp.expect('the access function is unchanged',
    pg_temp.sees(logi, format('SELECT public.conversation_operational_access(%L, %L)::int', acc, conv)), '0');

  -- the other profile gets nothing extra: once the chat is in the logistics stage, Commercial stays out
  INSERT INTO conversation_routing (conversation_id, account_id, stage, updated_by, version) VALUES (conv, acc, 'logistics', own, 1)
    ON CONFLICT (conversation_id) DO UPDATE SET stage = 'logistics';
  PERFORM pg_temp.expect('other profile', pg_temp.sees(com, chats) || pg_temp.sees(com, msgs), '00');
  DELETE FROM conversation_routing WHERE conversation_id = conv;

  UPDATE whatsapp_call_sessions SET state = 'connected', created_at = now() - interval '1 hour' WHERE call_id = 'wacid.view';
  PERFORM pg_temp.expect('long connected call', pg_temp.sees(logi, chats), '1');
  UPDATE whatsapp_call_sessions SET state = 'terminated' WHERE call_id = 'wacid.view';
  PERFORM pg_temp.expect('after hang up', pg_temp.sees(logi, chats) || pg_temp.sees(logi, msgs), '00');
  UPDATE whatsapp_call_sessions SET state = 'offered', created_at = now() - interval '6 minutes' WHERE call_id = 'wacid.view';
  PERFORM pg_temp.expect('stale offer', pg_temp.sees(logi, chats), '0');
END $$;

-- Routing rules. Runs last: its final case replaces the order lookup until the rollback.
DO $$
DECLARE u uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); acc uuid; other uuid;
        c uuid[] := ARRAY(SELECT gen_random_uuid() FROM generate_series(1, 9)); foreign_contact uuid := gen_random_uuid();
        o uuid; o2 uuid; i int;
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'route-a@example.invalid'), (u2, 'route-b@example.invalid');
  SELECT account_id INTO acc FROM profiles WHERE user_id = u;
  SELECT account_id INTO other FROM profiles WHERE user_id = u2;
  FOR i IN 1..9 LOOP
    INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c[i], u, acc, '5190000010' || i, 'C' || i);
  END LOOP;

  -- 1. no orders
  PERFORM pg_temp.event(acc, 'wacid.r1', 1, '51900000101');
  PERFORM pg_temp.expect('no orders', pg_temp.route(acc, 'wacid.r1'), 'commercial/no_active_order');

  -- 2. one active order
  o := pg_temp.order_(acc, c[2]);
  PERFORM pg_temp.event(acc, 'wacid.r2', 1, '51900000102');
  PERFORM pg_temp.expect('one active order', pg_temp.route(acc, 'wacid.r2'), 'logistics/active_order');

  -- 3. several orders, one still active
  o := pg_temp.order_(acc, c[3]); PERFORM pg_temp.cancel(acc, o, u);
  o2 := pg_temp.order_(acc, c[3]);
  PERFORM pg_temp.event(acc, 'wacid.r3', 1, '51900000103');
  PERFORM pg_temp.expect('mixed orders', pg_temp.route(acc, 'wacid.r3'), 'logistics/active_order');

  -- 4. every way an order finishes: cancelled, closed, delivered by carrier, delivered by hand, excluded
  o := pg_temp.order_(acc, c[4]); PERFORM pg_temp.cancel(acc, o, u);
  o := pg_temp.order_(acc, c[4]);
  INSERT INTO order_admin_closures (order_id, account_id, closed_by, closed_by_name, routing_result) VALUES (o, acc, u, 'QA', 'no_conversation');
  o := pg_temp.order_(acc, c[4]);
  INSERT INTO order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, created_by)
    VALUES (o, acc, '12345671', 'AB12', 'delivered', 'delivered', u);
  o := pg_temp.order_(acc, c[4]);
  INSERT INTO order_manual_deliveries (order_id, account_id, delivered_at, delivered_by_name) VALUES (o, acc, now(), 'QA');
  o := pg_temp.order_(acc, c[4]);
  INSERT INTO confirmed_order_list_exclusions (account_id, order_id, excluded_by) VALUES (acc, o, u);
  PERFORM pg_temp.event(acc, 'wacid.r4', 1, '51900000104');
  PERFORM pg_temp.expect('all finished', pg_temp.route(acc, 'wacid.r4'), 'commercial/no_active_order');

  -- 5. finished right before the next call; 6. finished during a call: that call keeps its profile
  o := pg_temp.order_(acc, c[5]);
  PERFORM pg_temp.event(acc, 'wacid.r5', 1, '51900000105');
  PERFORM pg_temp.cancel(acc, o, u);
  PERFORM pg_temp.event(acc, 'wacid.r5b', 1, '51900000105');
  PERFORM pg_temp.expect('new call after finishing', pg_temp.route(acc, 'wacid.r5b'), 'commercial/no_active_order');
  PERFORM pg_temp.event(acc, 'wacid.r5', 2, '51900000105', NULL, 'connected', 'status');
  PERFORM pg_temp.event(acc, 'wacid.r5', 3, '51900000105');
  UPDATE whatsapp_call_sessions SET inbound_route = 'commercial', inbound_route_reason = 'no_active_order' WHERE call_id = 'wacid.r5';
  PERFORM pg_temp.expect('call in progress keeps its profile', pg_temp.route(acc, 'wacid.r5'), 'logistics/active_order');

  -- 7. outgoing calls are not routed
  PERFORM pg_temp.event(acc, 'wacid.r7', 1, '51900000102', 'BUSINESS_INITIATED', 'connecting');
  PERFORM pg_temp.expect('outgoing', pg_temp.route(acc, 'wacid.r7'), '-/-');

  -- 8. tenant isolation: another account's order for the same number or contact does not count
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (foreign_contact, u2, other, '51900000106', 'other');
  PERFORM pg_temp.order_(other, foreign_contact);
  PERFORM pg_temp.event(acc, 'wacid.r8', 1, '51900000106');
  PERFORM pg_temp.expect('other account ignored', pg_temp.route(acc, 'wacid.r8'), 'commercial/no_active_order');
  PERFORM pg_temp.expect('lookup is account scoped', contact_has_active_order(acc, foreign_contact)::text, 'false');

  -- 9. Meta retries: one session, one decision
  PERFORM pg_temp.expect('retry is ignored', pg_temp.event(acc, 'wacid.r1', 1, '51900000101')::text, 'false');
  PERFORM pg_temp.order_(acc, c[1]);
  PERFORM pg_temp.event(acc, 'wacid.r1', 1, '51900000101');
  PERFORM pg_temp.event(acc, 'wacid.r1', 9, '51900000101');
  PERFORM pg_temp.expect('one session', (SELECT count(*)::text FROM whatsapp_call_sessions WHERE call_id = 'wacid.r1'), '1');
  PERFORM pg_temp.expect('decision unchanged', pg_temp.route(acc, 'wacid.r1'), 'commercial/no_active_order');

  -- a status event that arrives first does not decide; the connect does
  PERFORM pg_temp.event(acc, 'wacid.r9', 1, '51900000102', NULL, 'ringing', 'status');
  PERFORM pg_temp.expect('status first', pg_temp.route(acc, 'wacid.r9'), '-/-');
  PERFORM pg_temp.event(acc, 'wacid.r9', 2, '51900000102');
  PERFORM pg_temp.expect('connect decides', pg_temp.route(acc, 'wacid.r9'), 'logistics/active_order');

  -- 10. unsafe to tell: the call is kept, unrouted (previous behaviour)
  PERFORM pg_temp.event(acc, 'wacid.r10', 1, '51999999999');
  PERFORM pg_temp.expect('unknown caller', pg_temp.route(acc, 'wacid.r10'), '-/contact_unresolved');
  CREATE OR REPLACE FUNCTION public.contact_has_active_order(p_account uuid, p_contact uuid) RETURNS boolean
    LANGUAGE plpgsql STABLE AS 'BEGIN RAISE EXCEPTION ''synthetic lookup failure''; END';
  PERFORM pg_temp.expect('event still accepted', pg_temp.event(acc, 'wacid.r11', 1, '51900000102')::text, 'true');
  PERFORM pg_temp.expect('lookup failure', pg_temp.route(acc, 'wacid.r11'), '-/order_lookup_failed');

  PERFORM pg_temp.expect('browser roles cannot run the lookup',
    (has_function_privilege('authenticated', 'public.contact_has_active_order(uuid,uuid)', 'EXECUTE')
      OR has_function_privilege('anon', 'public.contact_has_active_order(uuid,uuid)', 'EXECUTE'))::text, 'false');
  RAISE NOTICE 'CALL_ROUTE_01_SQL: ALL PASS';
END $$;
ROLLBACK;
