-- F3-02B: the NOT VALID / VALIDATE split against a NON-EMPTY notifications table with synthetic rows that ARE and ARE NOT compatible with the new
-- constraints. Run against a database with ALL migrations applied:   psql -X -v ON_ERROR_STOP=1 -f supabase/ci/shalom-pickup-advisor-constraints-nonempty-test.sql
-- One transaction that ends in ROLLBACK (DDL is transactional in PostgreSQL), synthetic data only.
\set ON_ERROR_STOP on
BEGIN;

CREATE TEMP TABLE f (k text PRIMARY KEY, v uuid NOT NULL);
CREATE TEMP TABLE counted (n integer NOT NULL);
INSERT INTO counted VALUES (0);
CREATE FUNCTION pg_temp.expect(p_name text, p_actual text, p_expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF p_actual IS DISTINCT FROM p_expected THEN RAISE EXCEPTION 'FAIL %: got [%] expected [%]', p_name, p_actual, p_expected; END IF;
  UPDATE counted SET n = n + 1; RAISE NOTICE 'PASS %', p_name;
END $$;
CREATE FUNCTION pg_temp.valid(p_name text) RETURNS text LANGUAGE sql AS
  $$ SELECT convalidated::text FROM pg_constraint WHERE conname = p_name AND conrelid = 'public.notifications'::regclass $$;

DO $$
DECLARE u uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id, email) VALUES (u, 'adv-nonempty@example.invalid');
  INSERT INTO f VALUES ('uid', u);
  INSERT INTO f SELECT 'acc', account_id FROM public.profiles WHERE user_id = u;
END $$;

-- the state BEFORE the migration: neither new constraint exists, so incompatible rows can be inserted for the test
ALTER TABLE public.notifications DROP CONSTRAINT notifications_type_check;
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_pickup_advisor_unlinked;
INSERT INTO public.notifications (account_id, user_id, type, title) SELECT (SELECT v FROM f WHERE k='acc'), (SELECT v FROM f WHERE k='uid'), 'conversation_assigned', 'compatible 1';
INSERT INTO public.notifications (account_id, user_id, type, title) SELECT (SELECT v FROM f WHERE k='acc'), (SELECT v FROM f WHERE k='uid'), 'shalom_pickup_advisor', 'compatible 2 (new type, no link)';
INSERT INTO public.notifications (account_id, user_id, type, title) SELECT (SELECT v FROM f WHERE k='acc'), (SELECT v FROM f WHERE k='uid'), 'bogus_type', 'INCOMPATIBLE type';
INSERT INTO public.notifications (account_id, user_id, type, title, actor_user_id)
  SELECT (SELECT v FROM f WHERE k='acc'), (SELECT v FROM f WHERE k='uid'), 'shalom_pickup_advisor', 'INCOMPATIBLE advisor with an actor', (SELECT v FROM f WHERE k='uid');
SELECT pg_temp.expect('fixture: 4 rows in a non-empty table', (SELECT count(*)::text FROM public.notifications WHERE account_id = (SELECT v FROM f WHERE k='acc')), '4');

-- migration 1: ADD ... NOT VALID succeeds although incompatible rows exist (no scan under the lock)
\i supabase/migrations/20261212000000_shalom_pickup_advisor_notice.sql
SELECT pg_temp.expect('NOT VALID added with incompatible rows present', pg_temp.valid('notifications_type_check') || ':' || pg_temp.valid('notifications_pickup_advisor_unlinked'), 'false:false');

-- ... and is already enforced for NEW rows
CREATE FUNCTION pg_temp.try_insert(p_type text, p_actor boolean) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.notifications (account_id, user_id, type, title, actor_user_id)
    VALUES ((SELECT v FROM f WHERE k='acc'), (SELECT v FROM f WHERE k='uid'), p_type, 'probe', CASE WHEN p_actor THEN (SELECT v FROM f WHERE k='uid') END);
  RETURN 'inserted';
EXCEPTION WHEN check_violation THEN RETURN 'refused';
END $$;
SELECT pg_temp.expect('NOT VALID refuses a new unknown type', pg_temp.try_insert('bogus_type', false), 'refused');
SELECT pg_temp.expect('NOT VALID refuses a new linked advisor notice', pg_temp.try_insert('shalom_pickup_advisor', true), 'refused');
SELECT pg_temp.expect('NOT VALID accepts a new compatible row', pg_temp.try_insert('shalom_pickup_advisor', false), 'inserted');

-- migration 2 with incompatible rows: each VALIDATE refuses (23514) and changes nothing
CREATE FUNCTION pg_temp.validate_state(p_name text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format('ALTER TABLE public.notifications VALIDATE CONSTRAINT %I', p_name);
  RETURN 'validated';
EXCEPTION WHEN check_violation THEN RETURN 'refused';
END $$;
SELECT pg_temp.expect('VALIDATE refuses while an incompatible type exists', pg_temp.validate_state('notifications_type_check'), 'refused');
SELECT pg_temp.expect('VALIDATE refuses while a linked advisor notice exists', pg_temp.validate_state('notifications_pickup_advisor_unlinked'), 'refused');
SELECT pg_temp.expect('a refused VALIDATE leaves them NOT VALID', pg_temp.valid('notifications_type_check') || ':' || pg_temp.valid('notifications_pickup_advisor_unlinked'), 'false:false');

-- once the incompatible rows are gone the real migration validates; the compatible rows are untouched
DELETE FROM public.notifications WHERE title LIKE 'INCOMPATIBLE%';
\i supabase/migrations/20261212000001_shalom_pickup_advisor_validate.sql
SELECT pg_temp.expect('validated after the incompatible rows are removed', pg_temp.valid('notifications_type_check') || ':' || pg_temp.valid('notifications_pickup_advisor_unlinked'), 'true:true');
SELECT pg_temp.expect('compatible rows survive', (SELECT count(*)::text FROM public.notifications WHERE title LIKE 'compatible%'), '2');

SELECT 'SHALOM_PICKUP_ADVISOR_CONSTRAINTS_NONEMPTY=PASS (' || n || ' checks)' AS result FROM counted;
ROLLBACK;
