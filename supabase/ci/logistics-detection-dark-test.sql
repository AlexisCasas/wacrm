-- F3-01B: inert-by-default contract on disposable PostgreSQL only.
\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE v TEXT; fn REGPROCEDURE; n INTEGER; reason TEXT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace ns ON ns.oid=c.relnamespace
      WHERE ns.nspname='public' AND c.relname='logistics_incident_rules' AND c.relrowsecurity)
    OR NOT EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace ns ON ns.oid=c.relnamespace
      WHERE ns.nspname='public' AND c.relname='logistics_incident_detections' AND c.relrowsecurity)
  THEN RAISE EXCEPTION 'F3-01B RLS disabled'; END IF;

  SELECT pg_get_expr(d.adbin,d.adrelid) INTO STRICT v
    FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid=d.adrelid AND a.attnum=d.adnum
    JOIN pg_class c ON c.oid=d.adrelid JOIN pg_namespace ns ON ns.oid=c.relnamespace
    WHERE ns.nspname='public' AND c.relname='logistics_incident_rules' AND a.attname='enabled';
  IF v NOT IN ('false','false::boolean') THEN RAISE EXCEPTION 'F3-01B not OFF by default: %',v; END IF;

  SELECT count(*) INTO n FROM public.logistics_incident_rules;
  IF n<>0 THEN RAISE EXCEPTION 'F3-01B auto-enabled rule'; END IF;
  SELECT count(*) INTO n FROM public.logistics_incident_detections;
  IF n<>0 THEN RAISE EXCEPTION 'F3-01B created detections on migration'; END IF;

  fn:=to_regprocedure('public.run_logistics_detection(uuid,text,integer,timestamp with time zone)');
  IF fn IS NULL THEN RAISE EXCEPTION 'F3-01B function missing'; END IF;
  IF has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
  THEN RAISE EXCEPTION 'F3-01B browser role can run detector'; END IF;
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
  THEN RAISE EXCEPTION 'F3-01B service role cannot run detector'; END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger t JOIN pg_proc p ON p.oid=t.tgfoid
             WHERE NOT t.tgisinternal AND p.proname='run_logistics_detection')
  THEN RAISE EXCEPTION 'F3-01B trigger unexpectedly invokes detector'; END IF;
  -- Even a privileged explicit invocation must refuse an unconfigured account.
  SELECT public.run_logistics_detection(gen_random_uuid(),'AUD-03')->>'reason' INTO reason;
  IF reason IS DISTINCT FROM 'disabled'
  THEN RAISE EXCEPTION 'F3-01B default refusal missing: %',reason; END IF;
  RAISE NOTICE 'F3_01B_DARK_DATABASE=PASS';
END $$;
ROLLBACK;
