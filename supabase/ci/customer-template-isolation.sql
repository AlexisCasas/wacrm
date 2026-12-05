-- Synthetic disposable CI only: ownership, role properties, policy correlation and callable boundaries.
DO $$
DECLARE r record; v_policy text; v_role record;
BEGIN
  SELECT * INTO v_role FROM pg_roles WHERE rolname = 'wacrm_customer_template_owner';
  IF NOT FOUND OR v_role.rolcanlogin OR v_role.rolsuper OR v_role.rolbypassrls OR v_role.rolcreaterole OR v_role.rolcreatedb OR v_role.rolreplication THEN
    RAISE EXCEPTION 'invalid template owner privileges';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles p ON p.oid=m.roleid WHERE p.rolname='wacrm_customer_template_owner') THEN
    RAISE EXCEPTION 'template owner role has members: %', (SELECT string_agg(member_role.rolname, ',') FROM pg_auth_members m JOIN pg_roles p ON p.oid=m.roleid JOIN pg_roles member_role ON member_role.oid=m.member WHERE p.rolname='wacrm_customer_template_owner');
  END IF;
  IF has_schema_privilege('wacrm_customer_template_owner', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'template owner unexpectedly can create in public';
  END IF;
  FOR r IN SELECT p.oid, p.proname, p.prosecdef, owner.rolname FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace JOIN pg_roles owner ON owner.oid=p.proowner
    WHERE n.nspname='public' AND p.proname IN ('begin_order_customer_template','mark_order_customer_template_sending','finish_order_customer_template','resolve_order_customer_template')
  LOOP
    IF r.rolname <> 'wacrm_customer_template_owner' OR NOT r.prosecdef OR has_function_privilege('anon',r.oid,'EXECUTE') OR has_function_privilege('authenticated',r.oid,'EXECUTE') OR NOT has_function_privilege('service_role',r.oid,'EXECUTE') THEN
      RAISE EXCEPTION 'unsafe owner or execute permissions: %', r.proname;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public' AND p.proname IN ('begin_order_customer_template','mark_order_customer_template_sending','finish_order_customer_template','resolve_order_customer_template')) <> 4 THEN
    RAISE EXCEPTION 'expected four functions';
  END IF;
  SELECT pg_get_expr(p.polqual,p.polrelid) INTO v_policy FROM pg_policy p JOIN pg_class t ON t.oid=p.polrelid WHERE t.relname='order_customer_template_dispatches' AND p.polname='order_customer_template_dispatches_select';
  IF v_policy IS NULL OR v_policy NOT LIKE '%order_customer_template_dispatches.account_id%' OR v_policy NOT LIKE '%order_customer_template_dispatches.order_id%' THEN
    RAISE EXCEPTION 'dispatch RLS missing explicit outer correlation: %',v_policy;
  END IF;
END $$;
