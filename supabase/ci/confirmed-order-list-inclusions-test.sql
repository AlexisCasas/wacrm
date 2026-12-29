-- The exceptions list is closed to users: RLS on, service role reads only, and one row per order of the same account.
DO $$
DECLARE t CONSTANT regclass := 'public.confirmed_order_list_inclusions'::regclass;
BEGIN
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = t) THEN RAISE EXCEPTION 'CONFIRMED_INCLUSIONS FAIL: RLS off'; END IF;
  IF has_table_privilege('anon', t, 'SELECT,INSERT,UPDATE,DELETE') OR has_table_privilege('authenticated', t, 'SELECT,INSERT,UPDATE,DELETE')
     OR has_table_privilege('service_role', t, 'INSERT,UPDATE,DELETE') OR NOT has_table_privilege('service_role', t, 'SELECT') THEN
    RAISE EXCEPTION 'CONFIRMED_INCLUSIONS FAIL: grants';
  END IF;
  IF (SELECT count(*) FROM pg_constraint WHERE conrelid = t AND contype IN ('u', 'f')) <> 2 THEN
    RAISE EXCEPTION 'CONFIRMED_INCLUSIONS FAIL: constraints';
  END IF;
  RAISE NOTICE 'CONFIRMED_INCLUSIONS: ALL PASS';
END $$;
