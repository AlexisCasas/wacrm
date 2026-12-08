BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
\i quick-replies-preflight.sql
UPDATE quick_replies q SET mark_payment_pending = true
  FROM _exp e WHERE q.id = e.id AND q.account_id::text LIKE '4d04a2e0%' AND q.kind = 'text' AND md5(q.content_text) = e.md5 AND NOT q.mark_payment_pending;
DO $$ BEGIN
  IF (SELECT count(*) FROM quick_replies q JOIN _exp e ON e.id = q.id WHERE q.mark_payment_pending) <> 6 THEN RAISE EXCEPTION 'KIT_APPLY_FAILED: not all 6 are flagged'; END IF;
  IF (SELECT count(*) FROM quick_replies WHERE mark_payment_pending) <> 6 THEN RAISE EXCEPTION 'KIT_APPLY_FAILED: another quick reply is flagged'; END IF;
END $$;
COMMIT;
