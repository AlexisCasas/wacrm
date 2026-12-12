-- SHALOM-PACK-SKIP-01 hardening: the two replaced functions keep the owner and the EXECUTE set they had in production (md5 / ACL read 2026-12-07).
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('start_order_packaging', ARRAY['postgres','service_role'], '300e4e0a80746490829abfac019b1473'),
      ('order_logistics_ready_from_voucher_dispatch', ARRAY['postgres','wacrm_customer_template_owner'], '646b6335254ad2f6bc6ca208d3ec8101')
    ) AS x(fn, roles, body)
  LOOP
    IF NOT EXISTS (
      SELECT 1 FROM pg_proc p
       WHERE p.pronamespace = 'public'::regnamespace AND p.proname = r.fn AND p.prosecdef
         AND p.proowner = 'postgres'::regrole AND md5(p.prosrc) = r.body
         AND (SELECT array_agg(COALESCE(NULLIF(a.grantee, 0)::regrole::text, 'PUBLIC') ORDER BY COALESCE(NULLIF(a.grantee, 0)::regrole::text, 'PUBLIC'))
                FROM aclexplode(p.proacl) a WHERE a.privilege_type = 'EXECUTE') = r.roles
    ) THEN
      RAISE EXCEPTION 'unexpected owner, body or EXECUTE set on %', r.fn;
    END IF;
  END LOOP;
END $$;
