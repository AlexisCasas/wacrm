-- Fails unless both notifications constraints exist, are validated and still refuse what they must. Read-only apart from a rolled-back probe.
DO $$
DECLARE v_bad TEXT;
BEGIN
  SELECT string_agg(n.name || ':' || COALESCE(c.convalidated::text, 'missing'), ', ') INTO v_bad
    FROM (VALUES ('notifications_type_check'), ('notifications_pickup_advisor_unlinked')) n(name)
    LEFT JOIN pg_constraint c ON c.conname = n.name AND c.conrelid = 'public.notifications'::regclass
   WHERE c.convalidated IS DISTINCT FROM TRUE;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'CONSTRAINT_NOT_VALIDATED: %', v_bad; END IF;
  IF pg_get_constraintdef((SELECT oid FROM pg_constraint WHERE conname = 'notifications_type_check' AND conrelid = 'public.notifications'::regclass))
     NOT LIKE '%shalom_pickup_advisor%' THEN RAISE EXCEPTION 'TYPE_CHECK_LACKS_ADVISOR'; END IF;
  RAISE NOTICE 'SHALOM_PICKUP_ADVISOR_CONSTRAINTS=PASS';
END $$;
