-- POST-FIX-02: who sees the "Pago pendiente" marker (RLS). One transaction ending in ROLLBACK; synthetic users only.
BEGIN;
CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid; cv uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','admin','sup','comm','logi','owner_logi','none','foreign'] LOOP
    u := gen_random_uuid(); INSERT INTO auth.users (id, email) VALUES (u, 'pv-' || kk || '@example.invalid'); INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k='owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k='foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  -- 'owner' is the sole owner without any operational role
  -- account_id first: the trigger clear_operational_role_on_account_change resets operational_role when account_id changes,
  -- so operational_role is set in a SEPARATE following UPDATE (same pattern as commercial-payment-pending-test.sql).
  UPDATE profiles SET account_id = acc, account_role = 'admin' WHERE user_id = (SELECT v FROM ids WHERE k='admin');
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','comm','logi','none'));
  UPDATE profiles SET account_id = acc, account_role = 'admin' WHERE user_id = (SELECT v FROM ids WHERE k='owner_logi');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = (SELECT v FROM ids WHERE k='sup');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = (SELECT v FROM ids WHERE k='comm');
  UPDATE profiles SET operational_role = 'logistics' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('logi','owner_logi'));
  c := gen_random_uuid(); cv := gen_random_uuid();
  INSERT INTO contacts (id, user_id, account_id, phone, name) VALUES (c, (SELECT v FROM ids WHERE k='owner'), acc, '5196' || floor(random()*1e8)::int, 'PV');
  INSERT INTO conversations (id, user_id, account_id, contact_id) VALUES (cv, (SELECT v FROM ids WHERE k='owner'), acc, c);
  INSERT INTO public.commercial_payment_pending VALUES (acc, cv, now(), now() + interval '24 hours');
END $$;
CREATE FUNCTION pg_temp.visible(p_user text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE c uuid := (SELECT v FROM ids WHERE k = p_user); n int;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.commercial_payment_pending;
  RESET ROLE; RETURN n;
END $$;
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF; RAISE NOTICE 'PASS %', p_name; END $$;
DO $$
BEGIN
  PERFORM pg_temp.expect('sole owner (no operational role) sees it', pg_temp.visible('owner')::text, '1');
  PERFORM pg_temp.expect('admin sees it', pg_temp.visible('admin')::text, '1');
  PERFORM pg_temp.expect('supervisor sees it', pg_temp.visible('sup')::text, '1');
  PERFORM pg_temp.expect('commercial sees it', pg_temp.visible('comm')::text, '1');
  PERFORM pg_temp.expect('admin who is also logistics sees it (union)', pg_temp.visible('owner_logi')::text, '1');
  PERFORM pg_temp.expect('logistics-only member does not', pg_temp.visible('logi')::text, '0');
  PERFORM pg_temp.expect('member without permission does not', pg_temp.visible('none')::text, '0');
  PERFORM pg_temp.expect('owner of ANOTHER account does not', pg_temp.visible('foreign')::text, '0');
  PERFORM pg_temp.expect('anon has no access to the table or the function',
    (has_table_privilege('anon','public.commercial_payment_pending','SELECT') OR has_function_privilege('anon','public.can_view_commercial_payment_pending(uuid)','EXECUTE'))::text, 'false');
  PERFORM pg_temp.expect('authenticated still cannot write markers',
    (has_table_privilege('authenticated','public.commercial_payment_pending','INSERT') OR has_table_privilege('authenticated','public.commercial_payment_pending','UPDATE') OR has_table_privilege('authenticated','public.commercial_payment_pending','DELETE'))::text, 'false');
  RAISE NOTICE 'PAYMENT_PENDING_VISIBILITY_OK';
END $$;
ROLLBACK;
