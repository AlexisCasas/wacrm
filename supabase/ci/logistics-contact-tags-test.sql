-- Behaviour test for LOGISTICS-TAGS-01: the Logistics operational role may assign/remove EXISTING tags on contacts whose conversation it is
-- authorized to see, never on other contacts, never across accounts, and never create tag definitions. No migration is involved: this proves the
-- existing RLS (contact_tags / tags / conversations) is already sufficient, and that the API guard query (a conversations read with the caller's own
-- RLS client, src/lib/contacts/tag-access.ts) is exactly what separates the logistics stage from the commercial stage.
-- Run against a database that already has ALL migrations applied:  psql -v ON_ERROR_STOP=1 -f supabase/ci/logistics-contact-tags-test.sql
-- One transaction that ends in ROLLBACK, synthetic users/accounts only.
BEGIN;

CREATE TEMP TABLE ids (k text PRIMARY KEY, v uuid NOT NULL);

DO $$
DECLARE kk text; u uuid; acc uuid; acc_f uuid; c uuid; conv uuid; m uuid;
BEGIN
  FOREACH kk IN ARRAY ARRAY['owner','sup','comm','logi','none','foreign'] LOOP
    u := gen_random_uuid();
    INSERT INTO auth.users (id, email) VALUES (u, 'hnd-' || kk || '@example.invalid');
    INSERT INTO ids VALUES (kk, u);
  END LOOP;
  SELECT account_id INTO acc   FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'owner');
  SELECT account_id INTO acc_f FROM profiles WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO ids VALUES ('acc', acc), ('acc_f', acc_f);
  UPDATE profiles SET account_id = acc, account_role = 'agent' WHERE user_id IN (SELECT v FROM ids WHERE k IN ('sup','comm','logi','none'));
  -- areas (owner has NO area on purpose: account_role alone must grant nothing). 'foreign' is supervisor of its OWN account.
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = (SELECT v FROM ids WHERE k = 'sup');
  UPDATE profiles SET operational_role = 'commercial' WHERE user_id = (SELECT v FROM ids WHERE k = 'comm');
  UPDATE profiles SET operational_role = 'logistics'  WHERE user_id = (SELECT v FROM ids WHERE k = 'logi');
  UPDATE profiles SET operational_role = 'supervisor' WHERE user_id = (SELECT v FROM ids WHERE k = 'foreign');
  INSERT INTO order_integration_settings (account_id, logistics_mvp_enabled) VALUES (acc, TRUE), (acc_f, TRUE)
    ON CONFLICT (account_id) DO UPDATE SET logistics_mvp_enabled = TRUE;

  -- PRE (no order) and POST (with a confirmed order) conversations, 2 messages each, 1 reaction each; plus a conversation of the other account.
  FOREACH kk IN ARRAY ARRAY['pre','post','other'] LOOP
    c := gen_random_uuid(); conv := gen_random_uuid();
    INSERT INTO contacts (id, user_id, account_id, phone, name)
      VALUES (c, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'other' THEN 'foreign' ELSE 'owner' END), CASE WHEN kk = 'other' THEN acc_f ELSE acc END, '5199' || floor(random()*1e8)::int, 'HND ' || kk);
    INSERT INTO conversations (id, user_id, account_id, contact_id)
      VALUES (conv, (SELECT v FROM ids WHERE k = CASE WHEN kk = 'other' THEN 'foreign' ELSE 'owner' END), CASE WHEN kk = 'other' THEN acc_f ELSE acc END, c);
    INSERT INTO ids VALUES ('conv_' || kk, conv);
    INSERT INTO messages (conversation_id, sender_type, content_type, content_text) VALUES (conv, 'customer', 'text', 'hola ' || kk), (conv, 'agent', 'text', 'respuesta comercial ' || kk);
    SELECT id INTO m FROM messages WHERE conversation_id = conv ORDER BY created_at LIMIT 1;
    INSERT INTO message_reactions (message_id, conversation_id, actor_type, emoji) VALUES (m, conv, 'customer', 'x');
  END LOOP;
  INSERT INTO order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
    VALUES (acc, (SELECT v FROM ids WHERE k = 'conv_post'), 'HND cliente', '900000000', 'Prod', 1, 10, 'Lima', 'Seller', 'Seller', 'HND-ORDER-1', 'held');
  PERFORM public.apply_order_confirmed_routing(acc, (SELECT v FROM ids WHERE k = 'conv_post'), NULL, 'HND', (SELECT id FROM order_confirmations WHERE request_key = 'HND-ORDER-1'));
END $$;

CREATE FUNCTION pg_temp.uid(p text) RETURNS uuid LANGUAGE sql AS $$ SELECT v FROM ids WHERE k = p $$;

-- Runs one statement as `p_caller` (role authenticated) and returns: the count of rows (SELECT count), the affected rows (UPDATE) or OK/SQLSTATE (INSERT).
CREATE FUNCTION pg_temp.run(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); r text; n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN
    IF p_sql ILIKE 'select%' THEN
      EXECUTE p_sql INTO n; r := n::text;
    ELSIF p_sql ILIKE 'update%' OR p_sql ILIKE 'delete%' THEN
      EXECUTE p_sql; GET DIAGNOSTICS n = ROW_COUNT; r := n::text;
    ELSE
      EXECUTE p_sql; r := 'OK';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    r := 'ERR:' || SQLSTATE;
  END;
  RESET ROLE;
  RETURN r;
END $$;

CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  RAISE NOTICE 'PASS %', p_name;
END $$;


DO $$
DECLARE acc uuid := (SELECT v FROM ids WHERE k='acc'); acc_f uuid := (SELECT v FROM ids WHERE k='acc_f'); t uuid; i int;
BEGIN
  FOR i IN 0..1 LOOP
    t := gen_random_uuid();
    INSERT INTO tags (id, user_id, account_id, name, color) VALUES (t, (SELECT v FROM ids WHERE k='owner'), acc, 'LT-' || i, '#3b82f6');
    INSERT INTO ids VALUES ('tag_' || i, t);
  END LOOP;
  INSERT INTO tags (id, user_id, account_id, name, color) VALUES (gen_random_uuid(), (SELECT v FROM ids WHERE k='foreign'), acc_f, 'LT-foreign', '#ef4444');
  INSERT INTO ids SELECT 'tag_f', id FROM tags WHERE name = 'LT-foreign';
  INSERT INTO ids SELECT 'ct_post', contact_id FROM conversations WHERE id = (SELECT v FROM ids WHERE k='conv_post');
  INSERT INTO ids SELECT 'ct_pre',  contact_id FROM conversations WHERE id = (SELECT v FROM ids WHERE k='conv_pre');
  INSERT INTO ids SELECT 'ct_other', contact_id FROM conversations WHERE id = (SELECT v FROM ids WHERE k='conv_other');
END $$;

CREATE FUNCTION pg_temp.add_tag(p_caller text, p_contact text, p_tag text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.run(p_caller, 'insert into public.contact_tags (contact_id, tag_id) values (' || quote_literal(pg_temp.uid(p_contact)) || ', ' || quote_literal(pg_temp.uid(p_tag)) || ')') $$;
CREATE FUNCTION pg_temp.del_tag(p_caller text, p_contact text, p_tag text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.run(p_caller, 'delete from public.contact_tags where contact_id = ' || quote_literal(pg_temp.uid(p_contact)) || ' and tag_id = ' || quote_literal(pg_temp.uid(p_tag))) $$;
-- the API guard query, run as the caller (RLS-scoped, no service_role)
CREATE FUNCTION pg_temp.guard(p_caller text, p_contact text) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.run(p_caller, 'select count(*) from public.conversations where contact_id = ' || quote_literal(pg_temp.uid(p_contact))) $$;

CREATE FUNCTION pg_temp.diag(p_caller text, p_sql text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE c uuid := pg_temp.uid(p_caller); n bigint;
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', c, 'role', 'authenticated')::text, TRUE);
  PERFORM set_config('request.jwt.claim.sub', c::text, TRUE);
  SET LOCAL ROLE authenticated;
  BEGIN EXECUTE p_sql INTO n; RESET ROLE; RETURN n::text;
  EXCEPTION WHEN OTHERS THEN RESET ROLE; RETURN 'DIAG:' || SQLERRM; END;
END $$;
DO $$ BEGIN RAISE NOTICE '%', pg_temp.diag('logi', 'select count(*) from public.conversations where contact_id = ' || quote_literal(pg_temp.uid('ct_post'))); END $$;

DO $$
BEGIN
  -- 3) logistics can add / remove existing tags on a contact in its stage
  PERFORM pg_temp.expect('logistics guard sees its stage contact', pg_temp.guard('logi','ct_post'), '1');
  PERFORM pg_temp.expect('logistics adds tag 0', pg_temp.add_tag('logi','ct_post','tag_0'), 'OK');
  PERFORM pg_temp.expect('logistics adds tag 1 (several tags)', pg_temp.add_tag('logi','ct_post','tag_1'), 'OK');
  -- 9) no duplicates
  PERFORM pg_temp.expect('duplicate assignment rejected by the unique constraint', pg_temp.add_tag('logi','ct_post','tag_0'), 'ERR:23505');
  PERFORM pg_temp.expect('exactly one row per (contact, tag)', (SELECT count(*)::text FROM contact_tags WHERE contact_id = pg_temp.uid('ct_post') AND tag_id = pg_temp.uid('tag_0')), '1');
  -- 5) commercial sees what logistics assigned (same table, same account)
  PERFORM pg_temp.expect('commercial reads the contact tags logistics assigned', pg_temp.run('comm','select count(*) from public.contact_tags where contact_id = ' || quote_literal(pg_temp.uid('ct_post'))), '2');
  -- 4) logistics removes
  PERFORM pg_temp.expect('logistics removes tag 0', pg_temp.del_tag('logi','ct_post','tag_0'), '1');
  PERFORM pg_temp.expect('remaining tag still there', (SELECT count(*)::text FROM contact_tags WHERE contact_id = pg_temp.uid('ct_post')), '1');

  -- 1/2) commercial keeps working on ITS stage contact (add + remove)
  PERFORM pg_temp.expect('commercial adds on its stage contact', pg_temp.add_tag('comm','ct_pre','tag_0'), 'OK');
  PERFORM pg_temp.expect('commercial removes on its stage contact', pg_temp.del_tag('comm','ct_pre','tag_0'), '1');

  -- stage separation: the API guard query returns 0 for logistics on a commercial-stage contact (=> API answers 404, no write happens)
  PERFORM pg_temp.expect('logistics guard: commercial-stage contact is NOT visible', pg_temp.guard('logi','ct_pre'), '0');
  PERFORM pg_temp.expect('logistics guard: other-account contact is NOT visible', pg_temp.guard('logi','ct_other'), '0');
  -- (the table-level RLS itself is account-wide agent+, which is why the guard exists; commercial is deliberately left unguarded)
  PERFORM pg_temp.expect('baseline (documented): table RLS alone would let an agent write on a commercial-stage contact', pg_temp.add_tag('logi','ct_pre','tag_1'), 'OK');
  PERFORM pg_temp.expect('baseline cleanup', pg_temp.del_tag('logi','ct_pre','tag_1'), '1');

  -- 7) no permission: viewer cannot write, but can read
  UPDATE profiles SET account_role = 'viewer' WHERE user_id = pg_temp.uid('none');
  PERFORM pg_temp.expect('viewer cannot add', pg_temp.add_tag('none','ct_post','tag_0'), 'ERR:42501');
  PERFORM pg_temp.expect('viewer cannot remove (0 rows)', pg_temp.del_tag('none','ct_post','tag_1'), '0');
  PERFORM pg_temp.expect('tag still present after the viewer attempt', (SELECT count(*)::text FROM contact_tags WHERE contact_id = pg_temp.uid('ct_post')), '1');

  -- 8) another account cannot touch these contacts nor use these tags
  PERFORM pg_temp.expect('foreign supervisor cannot add on our contact', pg_temp.add_tag('foreign','ct_post','tag_0'), 'ERR:42501');
  PERFORM pg_temp.expect('foreign supervisor cannot remove on our contact', pg_temp.del_tag('foreign','ct_post','tag_1'), '0');
  PERFORM pg_temp.expect('our logistics cannot add on the foreign contact', pg_temp.add_tag('logi','ct_other','tag_0'), 'ERR:42501');
  PERFORM pg_temp.expect('foreign tag cannot be attached to our contact (account integrity)', left(pg_temp.add_tag('comm','ct_pre','tag_f'), 4), 'ERR:');
  PERFORM pg_temp.expect('foreign tag was not attached', (SELECT count(*)::text FROM contact_tags WHERE tag_id = pg_temp.uid('tag_f')), '0');

  -- logistics gets NO administrative power over tag definitions
  PERFORM pg_temp.expect('logistics cannot create a tag definition', pg_temp.run('logi','insert into public.tags (user_id, account_id, name, color) values (auth.uid(), ' || quote_literal(pg_temp.uid('acc')) || ', ''LT-new'', ''#000000'')'), 'ERR:42501');
  PERFORM pg_temp.expect('logistics cannot rename a tag definition', pg_temp.run('logi','update public.tags set name = ''hack'' where id = ' || quote_literal(pg_temp.uid('tag_1'))), '0');
  PERFORM pg_temp.expect('logistics cannot delete a tag definition', pg_temp.run('logi','delete from public.tags where id = ' || quote_literal(pg_temp.uid('tag_1'))), '0');
  PERFORM pg_temp.expect('logistics can read the tag catalog', pg_temp.run('logi','select count(*) from public.tags where id in (' || quote_literal(pg_temp.uid('tag_0')) || ',' || quote_literal(pg_temp.uid('tag_1')) || ')'), '2');
END $$;

ROLLBACK;
