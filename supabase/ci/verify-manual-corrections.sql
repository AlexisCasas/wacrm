-- OLVA-FIX-02 read-only catalog assertions for isolated QA (no data).
DO $v$
DECLARE
  t text; f text;
BEGIN
  FOREACH t IN ARRAY ARRAY['order_manual_carrier_document_withdrawals','order_manual_packaging_restarts'] LOOP
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid=('public.'||t)::regclass) THEN
      RAISE EXCEPTION 'CORRECTIONS_GUARD_FAIL: RLS disabled on %', t;
    END IF;
    IF has_table_privilege('anon','public.'||t,'SELECT') OR has_table_privilege('anon','public.'||t,'INSERT')
       OR has_table_privilege('authenticated','public.'||t,'INSERT') OR has_table_privilege('authenticated','public.'||t,'UPDATE')
       OR has_table_privilege('authenticated','public.'||t,'DELETE') OR has_table_privilege('service_role','public.'||t,'UPDATE')
       OR has_table_privilege('service_role','public.'||t,'DELETE') OR has_table_privilege('service_role','public.'||t,'INSERT') THEN
      RAISE EXCEPTION 'CORRECTIONS_GUARD_FAIL: unexpected direct privilege on %', t;
    END IF;
    IF NOT has_table_privilege('authenticated','public.'||t,'SELECT') THEN
      RAISE EXCEPTION 'CORRECTIONS_GUARD_FAIL: authenticated cannot read % through RLS', t;
    END IF;
  END LOOP;
  FOREACH f IN ARRAY ARRAY[
    'public.withdraw_manual_carrier_document(uuid,uuid,uuid,uuid,text,text,boolean)',
    'public.restart_manual_carrier_packaging(uuid,uuid,uuid,text,text)',
    'public.reopen_manual_carrier_packaging(uuid,uuid,uuid,uuid)',
    'public.start_manual_carrier_packaging(uuid,uuid,uuid,uuid)',
    'public.claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)'] LOOP
    IF has_function_privilege('anon',f,'EXECUTE') OR has_function_privilege('authenticated',f,'EXECUTE')
       OR NOT has_function_privilege('service_role',f,'EXECUTE') THEN
      RAISE EXCEPTION 'CORRECTIONS_GUARD_FAIL: wrong execute grants on %', f;
    END IF;
  END LOOP;
  IF has_function_privilege('authenticated','public.manual_corrections_append_only()','EXECUTE')
     OR has_function_privilege('authenticated','public.manual_receipt_dispatch_withdrawn_guard()','EXECUTE') THEN
    RAISE EXCEPTION 'CORRECTIONS_GUARD_FAIL: trigger functions executable by browser roles';
  END IF;
  RAISE NOTICE 'MANUAL_CORRECTIONS_PRIVILEGES_PASS';
END;
$v$;
