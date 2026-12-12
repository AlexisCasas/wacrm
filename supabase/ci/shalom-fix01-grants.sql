-- Synthetic disposable CI only. Two guards for the 2026-12-06 regression:
--   1. every public function that a SECURITY DEFINER function owned by a restricted wacrm_* role calls must be executable by that role;
--   2. the privileges of the repair are exactly the minimum.
DO $$
DECLARE r record; ref text; v_got text[]; v_want text[];
BEGIN
  FOR r IN
    SELECT p.proname, p.proowner, p.prosrc FROM pg_proc p JOIN pg_roles o ON o.oid = p.proowner
     WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef AND o.rolname LIKE 'wacrm\_%'
  LOOP
    FOR ref IN SELECT DISTINCT m[1] FROM regexp_matches(regexp_replace(r.prosrc, '--[^\n]*', '', 'g'), '([a-z_][a-z0-9_]*)\s*\(', 'g') AS m
    LOOP
      IF EXISTS (SELECT 1 FROM pg_proc f WHERE f.pronamespace = 'public'::regnamespace AND f.proname = ref)
         AND NOT EXISTS (SELECT 1 FROM pg_proc f WHERE f.pronamespace = 'public'::regnamespace AND f.proname = ref AND has_function_privilege(r.proowner, f.oid, 'EXECUTE')) THEN
        RAISE EXCEPTION '% (owner %) calls public.% without EXECUTE', r.proname, r.proowner::regrole, ref;
      END IF;
    END LOOP;
  END LOOP;

  SELECT array_agg(p.proname::text ORDER BY p.proname::text) INTO v_got
    FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) a
   WHERE a.grantee = 'wacrm_customer_template_owner'::regrole AND a.privilege_type = 'EXECUTE';
  v_want := ARRAY['begin_order_customer_template', 'finish_order_customer_template', 'mark_order_customer_template_sending',
                  'order_logistics_actor', 'order_logistics_lock', 'order_logistics_ready_from_voucher_dispatch',
                  'order_logistics_require_order', 'resolve_order_customer_template'];
  IF v_got IS DISTINCT FROM v_want THEN RAISE EXCEPTION 'unexpected EXECUTE set of the template owner: %', v_got; END IF;

  FOR r IN SELECT p.oid, p.proname FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
            AND p.proname IN ('order_logistics_lock', 'order_logistics_ready_from_voucher_dispatch')
  LOOP
    IF has_function_privilege('anon', r.oid, 'EXECUTE') OR has_function_privilege('authenticated', r.oid, 'EXECUTE') OR has_function_privilege('service_role', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% is exposed to an API role', r.proname;
    END IF;
  END LOOP;

  FOR r IN SELECT p.oid, p.proname, p.prosecdef FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'reconcile_order_customer_templates'
  LOOP
    IF r.prosecdef OR has_function_privilege('anon', r.oid, 'EXECUTE') OR has_function_privilege('authenticated', r.oid, 'EXECUTE') OR NOT has_function_privilege('service_role', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'unsafe reconciliation function';
    END IF;
  END LOOP;
END $$;
