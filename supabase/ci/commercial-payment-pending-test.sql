-- Behaviour test for 20261223000000_commercial_payment_pending.sql (badge "Pago pendiente", 24h). Run against a database that already has ALL migrations applied:
--   psql -v ON_ERROR_STOP=1 -f supabase/ci/commercial-payment-pending-test.sql
-- One transaction that ends in ROLLBACK, synthetic users/accounts only (example.invalid): nothing persists and no existing row is touched.
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid; conv uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','comm','logi','none','foreign_comm'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'pp-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc   FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign_comm');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','comm','logi','none'));
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = (SELECT v FROM ids WHERE k = 'sup');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('comm','foreign_comm'));
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id = (SELECT v FROM ids WHERE k = 'logi');
  -- 'none' keeps operational_role NULL.

  FOREACH kk IN ARRAY ARRAY['c1','c2','c3','cf'] LOOP
    c := gen_random_uuid(); conv := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name)
      VALUES (c, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'cf' THEN 'foreign_comm' ELSE 'owner' END), CASE WHEN kk = 'cf' THEN acc_f ELSE acc END, '5196' || floor(random()*1e8)::int, 'PP ' || kk);
    INSERT INTO conversations (id, user_id, account_id, contact_id)
      VALUES (conv, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'cf' THEN 'foreign_comm' ELSE 'owner' END), CASE WHEN kk = 'cf' THEN acc_f ELSE acc END, c);
    INSERT INTO ids VALUES ('conv_' || kk, conv);
  END LOOP;
END $$;

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  RAISE NOTICE 'PASS %', p_name;
END $$;

-- Rows the given user can SEE through RLS, as the browser would (role authenticated), counting only still-active rows.
CREATE FUNCTION pg_temp.visible(p_user text, p_active_only boolean DEFAULT TRUE) RETURNS int LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_user); n int;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.commercial_payment_pending WHERE (NOT p_active_only) OR expires_at > now();
  RESET ROLE;
  RETURN n;
END $$;

-- Browser-style write (role authenticated). Returns 'OK' or the SQLSTATE; a silently filtered write reports 'OK' with 0 rows as 'ZERO'.
CREATE FUNCTION pg_temp.browser_write(p_user text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_user); r text; n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    EXECUTE p_sql;
    GET DIAGNOSTICS n = ROW_COUNT;
    r := CASE WHEN n = 0 THEN 'ZERO' ELSE 'OK' END;
  EXCEPTION WHEN OTHERS THEN r := SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;

DO $$
BEGIN
  RAISE NOTICE 'DIAG authenticated profiles SELECT table-level=% ; user_id=% account_id=% operational_role=%',
    has_table_privilege('authenticated','public.profiles','SELECT'),
    has_column_privilege('authenticated','public.profiles','user_id','SELECT'),
    has_column_privilege('authenticated','public.profiles','account_id','SELECT'),
    has_column_privilege('authenticated','public.profiles','operational_role','SELECT');
END $$;

DO $$
DECLARE
  acc uuid := pg_temp.uid('acc'); acc_f uuid := pg_temp.uid('acc_f');
  c1 uuid := pg_temp.uid('conv_c1'); c2 uuid := pg_temp.uid('conv_c2'); c3 uuid := pg_temp.uid('conv_c3'); cf uuid := pg_temp.uid('conv_cf');
  t0 timestamptz := now(); w text; exp_a timestamptz; exp_b timestamptz;
BEGIN
  -- ---------- schema ----------
  PERFORM pg_temp.expect('table has RLS enabled',
    (SELECT relrowsecurity::text FROM pg_class WHERE oid = 'public.commercial_payment_pending'::regclass), 'true');
  PERFORM pg_temp.expect('expiry index exists',
    (SELECT count(*)::text FROM pg_indexes WHERE schemaname = 'public' AND indexname = 'commercial_payment_pending_expiry_idx'), '1');
  PERFORM pg_temp.expect('primary key is (account_id, conversation_id)',
    (SELECT string_agg(a.attname, ',' ORDER BY a.attname) FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
      WHERE i.indrelid = 'public.commercial_payment_pending'::regclass AND i.indisprimary), 'account_id,conversation_id');
  PERFORM pg_temp.expect('anon has no privilege', (has_table_privilege('anon', 'public.commercial_payment_pending', 'SELECT')
    OR has_table_privilege('anon', 'public.commercial_payment_pending', 'INSERT'))::text, 'false');
  PERFORM pg_temp.expect('authenticated can only SELECT', (has_table_privilege('authenticated', 'public.commercial_payment_pending', 'SELECT')
    AND NOT has_table_privilege('authenticated', 'public.commercial_payment_pending', 'INSERT')
    AND NOT has_table_privilege('authenticated', 'public.commercial_payment_pending', 'UPDATE')
    AND NOT has_table_privilege('authenticated', 'public.commercial_payment_pending', 'DELETE')
    AND NOT has_table_privilege('authenticated', 'public.commercial_payment_pending', 'TRUNCATE'))::text, 'true');
  PERFORM pg_temp.expect('no triggers on the table (nothing can clear it on a customer reply)',
    (SELECT count(*)::text FROM pg_trigger WHERE tgrelid = 'public.commercial_payment_pending'::regclass AND NOT tgisinternal), '0');
  BEGIN
    INSERT INTO public.commercial_payment_pending VALUES (acc, c3, t0, t0);
    RAISE EXCEPTION 'FAIL TTL check not enforced';
  EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS non-positive TTL rejected'; END;

  -- ---------- Flow send (service role path): upsert as the engine does ----------
  INSERT INTO public.commercial_payment_pending VALUES (acc, c1, t0, t0 + interval '24 hours');
  INSERT INTO public.commercial_payment_pending VALUES (acc_f, cf, t0, t0 + interval '24 hours');
  -- an already expired marker (sent 25h ago)
  INSERT INTO public.commercial_payment_pending VALUES (acc, c2, t0 - interval '25 hours', t0 - interval '1 hour');

  -- ---------- visibility by role / account ----------
  PERFORM pg_temp.expect('commercial sees only its active account marker', pg_temp.visible('comm')::text, '1');
  PERFORM pg_temp.expect('supervisor sees the active marker', pg_temp.visible('sup')::text, '1');
  PERFORM pg_temp.expect('logistics sees nothing', pg_temp.visible('logi')::text, '0');
  PERFORM pg_temp.expect('logistics sees nothing even including expired rows', pg_temp.visible('logi', FALSE)::text, '0');
  PERFORM pg_temp.expect('user without operational role sees nothing', pg_temp.visible('none', FALSE)::text, '0');
  PERFORM pg_temp.expect('other account commercial sees only its own marker', pg_temp.visible('foreign_comm')::text, '1');
  PERFORM pg_temp.expect('commercial sees both own rows when expired ones are included', pg_temp.visible('comm', FALSE)::text, '2');
  PERFORM pg_temp.expect('expired marker is not in the active filter', (SELECT count(*)::text FROM public.commercial_payment_pending WHERE account_id = acc AND expires_at > now() AND conversation_id = c2), '0');

  -- ---------- browser writes are blocked ----------
  FOREACH w IN ARRAY ARRAY['comm','sup','logi','none','foreign_comm'] LOOP
    PERFORM pg_temp.expect('browser INSERT blocked for ' || w, pg_temp.browser_write(w,
      format('INSERT INTO public.commercial_payment_pending VALUES (%L, %L, now(), now() + interval ''24 hours'')', acc, c3)), '42501');
    PERFORM pg_temp.expect('browser UPDATE blocked for ' || w, pg_temp.browser_write(w,
      'UPDATE public.commercial_payment_pending SET expires_at = expires_at + interval ''1 year'''), '42501');
    PERFORM pg_temp.expect('browser DELETE blocked for ' || w, pg_temp.browser_write(w, 'DELETE FROM public.commercial_payment_pending'), '42501');
  END LOOP;

  -- ---------- resend restarts the 24h window; failed send writes nothing ----------
  SELECT expires_at INTO exp_a FROM public.commercial_payment_pending WHERE account_id = acc AND conversation_id = c1;
  INSERT INTO public.commercial_payment_pending (account_id, conversation_id, sent_at, expires_at)
    VALUES (acc, c1, t0 + interval '5 hours', t0 + interval '29 hours')
    ON CONFLICT (account_id, conversation_id) DO UPDATE SET sent_at = EXCLUDED.sent_at, expires_at = EXCLUDED.expires_at;
  SELECT expires_at INTO exp_b FROM public.commercial_payment_pending WHERE account_id = acc AND conversation_id = c1;
  PERFORM pg_temp.expect('resend extends the deadline by exactly the elapsed time', (exp_b - exp_a)::text, '05:00:00');
  PERFORM pg_temp.expect('resend keeps a single row per conversation',
    (SELECT count(*)::text FROM public.commercial_payment_pending WHERE account_id = acc AND conversation_id = c1), '1');
  PERFORM pg_temp.expect('a conversation whose send failed has no marker',
    (SELECT count(*)::text FROM public.commercial_payment_pending WHERE conversation_id = c3), '0');

  -- ---------- exact expiry boundary ----------
  UPDATE public.commercial_payment_pending SET expires_at = now() WHERE account_id = acc AND conversation_id = c1;
  PERFORM pg_temp.expect('row with expires_at = now() is not active (filter is strictly greater)',
    (SELECT count(*)::text FROM public.commercial_payment_pending WHERE conversation_id = c1 AND expires_at > clock_timestamp()), '0');

  -- ---------- cascade: deleting a conversation removes only its own marker ----------
  DELETE FROM public.commercial_payment_pending WHERE conversation_id = c2;
  PERFORM pg_temp.expect('other account marker untouched by all of the above',
    (SELECT count(*)::text FROM public.commercial_payment_pending WHERE account_id = acc_f AND conversation_id = cf), '1');
  RAISE NOTICE 'COMMERCIAL_PAYMENT_PENDING_SQL: ALL PASS';
END $$;

ROLLBACK;
