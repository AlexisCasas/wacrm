-- READ-ONLY. Needs the temp table _exp(id, title, len, md5) loaded by the runner from the read-only audit (KIT_QR_EXPECTED).
-- Verifies the migration is applied, the 6 ids are exactly the approved ones, belong to ONE account (prefix 4d04a2e0), are text, and title/length/md5 match.
DO $$
DECLARE bad text := ''; r record; ids uuid[] := ARRAY[
  '7e5fe7fa-5960-42b3-8352-f7717edb81f8','c96f39b9-25b7-4df6-8803-af013be5a9d9','a41cdbdb-6f0c-4892-b23b-d5c4c25f5f9d',
  '69565e2f-909e-41e4-90ef-a2c51c205905','b4c63c59-9cbe-46d9-822e-6c787891cea2','4e69597d-da40-4c56-8007-cadb4fa0efc1']::uuid[];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name='quick_replies' AND column_name='mark_payment_pending') THEN
    RAISE EXCEPTION 'KIT_PREFLIGHT_FAILED: migration 20261226000000 is not applied'; END IF;
  IF (SELECT count(*) FROM _exp) <> 6 OR (SELECT count(*) FROM _exp WHERE id = ANY(ids)) <> 6 THEN RAISE EXCEPTION 'KIT_PREFLIGHT_FAILED: expected file is not exactly the 6 approved ids'; END IF;
  IF (SELECT count(DISTINCT account_id) FROM quick_replies WHERE id = ANY(ids)) <> 1
     OR EXISTS (SELECT 1 FROM quick_replies WHERE id = ANY(ids) AND account_id::text NOT LIKE '4d04a2e0%') THEN
    RAISE EXCEPTION 'KIT_PREFLIGHT_FAILED: ids are not all in the approved account'; END IF;
  FOR r IN SELECT e.*, q.title AS qt, q.kind, length(q.content_text) AS qlen, md5(q.content_text) AS qmd5
           FROM _exp e LEFT JOIN quick_replies q ON q.id = e.id LOOP
    IF r.qt IS NULL THEN bad := bad || format(' [%s missing]', r.id);
    ELSIF r.kind <> 'text' OR r.qt <> r.title OR r.qlen <> r.len OR r.qmd5 <> r.md5 THEN bad := bad || format(' [%s title/kind/len/md5 differs]', r.id); END IF;
  END LOOP;
  IF bad <> '' THEN RAISE EXCEPTION 'KIT_PREFLIGHT_FAILED:%', bad; END IF;
  RAISE NOTICE 'quick replies preflight OK (6 rows match the audit)';
END $$;
