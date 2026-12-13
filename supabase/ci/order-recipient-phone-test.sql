-- Behaviour test for the recipient phone of an order. Run against a database with ALL migrations applied:
--   psql -v ON_ERROR_STOP=1 -f supabase/ci/order-recipient-phone-test.sql
-- One transaction that ends in ROLLBACK, synthetic data only.
BEGIN;
CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE res (n int GENERATED ALWAYS AS IDENTITY, name text, ok boolean, detail text);

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','logi','comm','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'rcp-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc   FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('logi','comm'));
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id = (SELECT v FROM ids WHERE k = 'logi');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = (SELECT v FROM ids WHERE k = 'comm');
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  -- two contacts / two orders in the account, one order in the other account
  FOREACH kk IN ARRAY ARRAY['a','b','f'] LOOP
    c := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name)
      VALUES (c, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'f' THEN 'foreign' ELSE 'owner' END), CASE WHEN kk = 'f' THEN acc_f ELSE acc END, '519' || lpad((floor(random()*1e8))::int::text, 8, '0'), 'RCP ' || kk);
    INSERT INTO ids VALUES ('contact_' || kk, c);
    INSERT INTO order_confirmations (account_id, contact_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      VALUES (CASE WHEN kk = 'f' THEN acc_f ELSE acc END, c, 'RCP cliente ' || kk, CASE kk WHEN 'a' THEN '+51 900 000 001' WHEN 'b' THEN '51900000002' ELSE '51900111222' END,
              'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'RCP-ORDER-' || kk, 'held');
    INSERT INTO ids VALUES ('order_' || kk, (SELECT id FROM order_confirmations WHERE request_key = 'RCP-ORDER-' || kk));
  END LOOP;
END $$;

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;
CREATE FUNCTION pg_temp.chk(p_name text, p_ok boolean, p_detail text DEFAULT '') RETURNS void LANGUAGE sql AS $$ INSERT INTO res (name, ok, detail) VALUES (p_name, COALESCE(p_ok, FALSE), p_detail) $$;
-- runs the setter and returns the jsonb text or ERR:<sqlstate>
CREATE FUNCTION pg_temp.setp(p_actor text, p_order text, p_phone text, p_reason text DEFAULT 'prueba') RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  r := public.set_order_recipient_phone(pg_temp.uid('acc'), pg_temp.uid(p_actor), pg_temp.uid(p_order), p_phone, p_reason);
  RETURN r::text;
EXCEPTION WHEN OTHERS THEN RETURN 'ERR:' || SQLSTATE;
END $$;
-- search as an authenticated member of the account
CREATE FUNCTION pg_temp.search(p_caller text, p_account text, p_phones text[]) RETURNS uuid[] LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); a uuid := pg_temp.uid(p_account); r uuid[];
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  SELECT COALESCE(array_agg(contact_id ORDER BY contact_id), '{}') INTO r FROM public.search_order_contacts_by_phone_window(a, p_phones);
  RESET ROLE;
  RETURN r;
EXCEPTION WHEN OTHERS THEN RESET ROLE; RAISE;
END $$;

-- 1. before: the recipient phone finds nothing, the WhatsApp phone of the order finds its contact
SELECT pg_temp.chk('before: recipient phone finds nothing', pg_temp.search('owner', 'acc', ARRAY['900000003']) = '{}');
SELECT pg_temp.chk('before: order phone still finds the contact', pg_temp.search('owner', 'acc', ARRAY['51900000001']) = ARRAY[pg_temp.uid('contact_a')]);

-- 2. only logistics/supervisor profiles of the account may write; nothing is written on refusal
SELECT pg_temp.chk('commercial profile refused', pg_temp.setp('comm', 'order_a', '900000003') = 'ERR:42501');
SELECT pg_temp.chk('profile of another account refused', pg_temp.setp('foreign', 'order_a', '900000003') = 'ERR:42501');
SELECT pg_temp.chk('missing reason refused', pg_temp.setp('logi', 'order_a', '900000003', '  ') = 'ERR:22023');
SELECT pg_temp.chk('invalid phone refused', pg_temp.setp('logi', 'order_a', '12ab') = 'ERR:22023');
SELECT pg_temp.chk('order of another account not found', (pg_temp.setp('logi', 'order_f', '900000003')::jsonb ->> 'reason') = 'order_not_found');
SELECT pg_temp.chk('nothing written so far', (SELECT count(*) FROM order_recipient_phones) = 0);

-- 3. happy path
SELECT pg_temp.chk('logistics sets the recipient phone', (pg_temp.setp('logi', 'order_a', '+51 900 000 003')::jsonb ->> 'changed') = 'true');
SELECT pg_temp.chk('recipient phone finds the contact', pg_temp.search('owner', 'acc', ARRAY['51900000003']) = ARRAY[pg_temp.uid('contact_a')]);
SELECT pg_temp.chk('order phone still finds the same contact', pg_temp.search('owner', 'acc', ARRAY['51900000001']) = ARRAY[pg_temp.uid('contact_a')]);
SELECT pg_temp.chk('both phones in one search return ONE row per contact', pg_temp.search('owner', 'acc', ARRAY['51900000001','51900000003']) = ARRAY[pg_temp.uid('contact_a')]);
SELECT pg_temp.chk('order WhatsApp phone untouched', (SELECT phone FROM order_confirmations WHERE id = pg_temp.uid('order_a')) = '+51 900 000 001');
SELECT pg_temp.chk('audit row written', (SELECT count(*) FROM order_edits WHERE order_id = pg_temp.uid('order_a') AND changes ? 'recipient_phone') = 1);
SELECT pg_temp.chk('other order untouched', (SELECT count(*) FROM order_recipient_phones WHERE order_id = pg_temp.uid('order_b')) = 0);

-- 4. idempotence, equal-to-order-phone, change, clear
SELECT pg_temp.chk('same value again is a no-op', (pg_temp.setp('logi', 'order_a', '51900000003')::jsonb ->> 'changed') = 'false');
SELECT pg_temp.chk('order own phone is not stored twice', (pg_temp.setp('logi', 'order_b', '900000002')::jsonb ->> 'reason') = 'same_as_order_phone');
SELECT pg_temp.chk('change replaces the old value', (pg_temp.setp('logi', 'order_a', '900000004')::jsonb ->> 'changed') = 'true');
SELECT pg_temp.chk('old phone no longer matches and new phone finds contact', pg_temp.search('owner', 'acc', ARRAY['51900000003']) = '{}' AND pg_temp.search('owner', 'acc', ARRAY['900000004']) = ARRAY[pg_temp.uid('contact_a')]);
SELECT pg_temp.chk('audit keeps old and new', (SELECT count(*) FROM order_edits WHERE order_id = pg_temp.uid('order_a') AND changes->'recipient_phone'->>'old' = '+51 900 000 003' AND changes->'recipient_phone'->>'new' = '900000004') = 1);
SELECT pg_temp.chk('blank clears it', (pg_temp.setp('logi', 'order_a', '')::jsonb ->> 'changed') = 'true');
SELECT pg_temp.chk('clearing removes the stored row', (SELECT count(*) FROM order_recipient_phones) = 0);

-- 5. isolation: a member of another account never sees the row nor finds the contact through it
SELECT pg_temp.setp('logi', 'order_a', '900000003');
SELECT pg_temp.chk('other account search finds nothing', pg_temp.search('foreign', 'acc_f', ARRAY['51900000003']) = '{}');
SELECT pg_temp.chk('foreign member cannot search the target account directly', pg_temp.search('foreign', 'acc', ARRAY['51900000003']) = '{}');
SELECT pg_temp.chk('authenticated cannot call the writer', (SELECT has_function_privilege('authenticated', 'public.set_order_recipient_phone(uuid,uuid,uuid,text,text,timestamptz)', 'EXECUTE')) = FALSE);
SELECT pg_temp.chk('authenticated cannot write the table', (SELECT has_table_privilege('authenticated', 'public.order_recipient_phones', 'INSERT')) = FALSE);

-- 6. the new lookup is indexed (planner is forced away from sequential scans on purpose; tiny tables would otherwise scan)
SET LOCAL enable_seqscan = off;
CREATE FUNCTION pg_temp.plan_uses(p_idx text) RETURNS boolean LANGUAGE plpgsql AS $$
DECLARE j json; BEGIN
  EXECUTE format('EXPLAIN (FORMAT JSON) SELECT o.contact_id FROM public.order_recipient_phones r JOIN public.order_confirmations o ON o.id = r.order_id AND o.account_id = r.account_id WHERE r.account_id = %L AND r.phone_digits = ANY(%L)', pg_temp.uid('acc'), ARRAY['51900000003']) INTO j;
  RETURN j::text LIKE '%' || p_idx || '%';
END $$;
SELECT pg_temp.chk('recipient lookup uses its index', pg_temp.plan_uses('order_recipient_phones_account_digits_idx'));
SELECT pg_temp.chk('recipient index exists', EXISTS (SELECT 1 FROM pg_indexes WHERE indexname = 'order_recipient_phones_account_digits_idx'));
-- Use the second order, which has no recipient audit history; test the parent FK,
-- not a manual delete of the child. All rows are disposable and rolled back.
INSERT INTO public.order_recipient_phones (order_id, account_id, phone, set_by, set_by_name)
VALUES (pg_temp.uid('order_b'), pg_temp.uid('acc'), '900000005', pg_temp.uid('logi'), 'QA');
SELECT pg_temp.chk('FK cascade fixture exists', EXISTS (SELECT 1 FROM public.order_recipient_phones WHERE order_id = pg_temp.uid('order_b')));
WITH d AS (DELETE FROM public.order_confirmations WHERE id = pg_temp.uid('order_b') RETURNING 1)
SELECT pg_temp.chk('FK cascade fixture parent deleted', count(*) = 1) FROM d;
SELECT pg_temp.chk('FK cascade: deleting the order removes the row', NOT EXISTS (SELECT 1 FROM public.order_recipient_phones WHERE order_id = pg_temp.uid('order_b')));

SELECT n, CASE WHEN ok THEN 'PASS' ELSE 'FAIL' END AS result, name, detail FROM res ORDER BY n;
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM res WHERE NOT ok) THEN RAISE EXCEPTION 'order recipient phone test failed: %', (SELECT string_agg(name, '; ') FROM res WHERE NOT ok); END IF;
END $$;
ROLLBACK;
