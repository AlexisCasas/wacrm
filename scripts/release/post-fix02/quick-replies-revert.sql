BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
\i quick-replies-preflight.sql
UPDATE quick_replies q SET mark_payment_pending = false FROM _exp e WHERE q.id = e.id AND q.account_id::text LIKE '4d04a2e0%';
DO $$ BEGIN
  IF EXISTS (SELECT 1 FROM quick_replies q JOIN _exp e ON e.id = q.id WHERE q.mark_payment_pending) THEN RAISE EXCEPTION 'KIT_REVERT_FAILED'; END IF;
END $$;
COMMIT;
