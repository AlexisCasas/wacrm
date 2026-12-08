-- Disposable CI: the schema rebuilt from the repository must match production for the historical Shalom recovery.
-- Every value was read from production on 2026-12-07 with a read-only query. This script reads only.
DO $$
DECLARE r record; p record; n integer;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('apply_shipment_poll', 'f64d0eb9a26c51defe810fef8144e955', true),
    ('claim_shipment_polls', 'ae32064513c7b4f1ae4a0eddda25ad57', true),
    ('evaluate_destination_alerts', 'd39f9b5b50afdf8d6433d31e78f9cd9c', true),
    ('evaluate_pickup_day15', 'f3b5313e2f6ce73813a71169b3dad5b2', true),
    ('order_shipments_apply_voucher', '51561652e928a237f116ff57a7600ddb', false),
    ('order_shipments_arrival_message', 'b4cb9beb0c58442be8976a4c8f33bff7', false),
    ('order_shipments_classify_voucher', '3bfeca760268a384cef37691ecd43003', false),
    ('order_shipments_mark_historical_first_status', 'e57b049ea139ffc24b0e2e9b4c6ae3ed', false),
    ('reconcile_shalom_historical_selected', 'c53cba515a088db2f01614ec94013f6c', true),
    ('reconcile_shalom_voucher_shipments', 'e59b8ae18bb81406fb1db2cf80888df4', true),
    ('stop_order_shipment', '400e35402e5ce734f762942d2ebd9bab', true)
  ) AS t(fn, md5, service)
  LOOP
    SELECT count(*) INTO n FROM pg_proc x WHERE x.pronamespace = 'public'::regnamespace AND x.proname = r.fn;
    IF n <> 1 THEN RAISE EXCEPTION 'not production parity: % has % definitions', r.fn, n; END IF;
    SELECT x.oid, md5(x.prosrc) AS body, x.proowner, x.prosecdef, x.proconfig INTO p
      FROM pg_proc x WHERE x.pronamespace = 'public'::regnamespace AND x.proname = r.fn;
    IF p.body <> r.md5 THEN RAISE EXCEPTION 'not production parity: % body %', r.fn, p.body; END IF;
    IF p.proowner <> 'postgres'::regrole OR NOT p.prosecdef OR p.proconfig IS DISTINCT FROM ARRAY['search_path=public'] THEN
      RAISE EXCEPTION 'not production parity: % owner/security', r.fn;
    END IF;
    IF has_function_privilege('anon', p.oid, 'EXECUTE') OR has_function_privilege('authenticated', p.oid, 'EXECUTE')
       OR has_function_privilege('service_role', p.oid, 'EXECUTE') <> r.service THEN
      RAISE EXCEPTION 'not production parity: % grants', r.fn;
    END IF;
  END LOOP;

  SELECT count(*) INTO n FROM information_schema.columns
   WHERE table_schema = 'public' AND table_name = 'order_shipments'
     AND ((column_name = 'historical_first_status_pending' AND data_type = 'boolean' AND is_nullable = 'NO' AND column_default = 'false')
       OR (column_name = 'historical_silent_episode' AND data_type = 'integer' AND is_nullable = 'YES' AND column_default IS NULL));
  IF n <> 2 THEN RAISE EXCEPTION 'not production parity: historical columns'; END IF;

  SELECT count(*) INTO n FROM pg_trigger WHERE tgrelid = 'public.order_shipments'::regclass AND tgenabled = 'O'
     AND tgname IN ('order_shipments_arrival', 'order_shipments_historical_first_status');
  IF n <> 2 THEN RAISE EXCEPTION 'not production parity: triggers'; END IF;
END $$;
