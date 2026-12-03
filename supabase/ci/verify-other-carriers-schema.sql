-- Other Carriers SQL QA: schema-only assertions on an empty ephemeral DB.
-- No inserts, messages, customers, external services, or production objects.
DO $qa$
DECLARE
  t text;
  constraint_name text;
  f text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'order_tracking_modes',
    'order_tracking_mode_events',
    'order_manual_carrier_documents',
    'order_manual_carrier_packaging',
    'order_manual_packaging_dispatches',
    'order_manual_carrier_status_events',
    'order_manual_carrier_receipt_dispatches',
    'order_manual_carrier_receipt_resolution_events',
    'order_manual_receipt_interruption_events',
    'order_manual_receipt_claim_cancellations'
  ] LOOP
    IF to_regclass('public.' || t) IS NULL THEN
      RAISE EXCEPTION 'MANUAL_SCHEMA_FAIL: missing table %', t;
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='public' AND c.relname=t AND c.relrowsecurity
    ) THEN
      RAISE EXCEPTION 'MANUAL_SCHEMA_FAIL: RLS not enabled on %', t;
    END IF;
  END LOOP;

  FOREACH constraint_name IN ARRAY ARRAY[
    'manual_carrier_packaging_document_fk',
    'manual_carrier_receipt_dispatch_document_fk',
    'manual_receipt_resolution_dispatch_owner_fk',
    'manual_receipt_interruption_dispatch_owner_fk',
    'manual_receipt_claim_cancel_dispatch_owner_fk'
  ] LOOP
    IF NOT EXISTS (
      SELECT 1 FROM pg_constraint
      WHERE conname=constraint_name AND contype='f' AND convalidated
        AND cardinality(conkey)=3 AND cardinality(confkey)=3
    ) THEN
      RAISE EXCEPTION 'MANUAL_SCHEMA_FAIL: missing/unvalidated composite FK %', constraint_name;
    END IF;
  END LOOP;

  IF NOT EXISTS (
    SELECT 1 FROM pg_attribute a
    JOIN pg_class c ON c.oid=a.attrelid
    JOIN pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public' AND c.relname='order_tracking_modes'
      AND a.attname='tracking_mode' AND a.attnotnull
      AND pg_get_expr((SELECT adbin FROM pg_attrdef
        WHERE adrelid=a.attrelid AND adnum=a.attnum),a.attrelid) LIKE '%shalom%'
  ) THEN
    RAISE EXCEPTION 'MANUAL_SCHEMA_FAIL: Shalom default missing';
  END IF;

  FOREACH f IN ARRAY ARRAY[
    'configure_order_tracking_mode(uuid,uuid,uuid,text,text)',
    'start_manual_carrier_packaging(uuid,uuid,uuid,uuid)',
    'claim_manual_packaging_dispatch(uuid,uuid,uuid,text,text,text)',
    'resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text)',
    'transition_manual_carrier_status(uuid,uuid,uuid,text,text)',
    'pending_manual_carrier_order_ids(uuid,timestamptz,uuid,integer)',
    'flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text)',
    'cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text)'
  ] LOOP
    IF to_regprocedure('public.' || f) IS NULL THEN
      RAISE EXCEPTION 'MANUAL_SCHEMA_FAIL: missing RPC %', f;
    END IF;
  END LOOP;

  IF has_function_privilege('anon',
     'public.configure_order_tracking_mode(uuid,uuid,uuid,text,text)', 'EXECUTE')
    OR has_function_privilege('authenticated',
     'public.configure_order_tracking_mode(uuid,uuid,uuid,text,text)', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'MANUAL_SCHEMA_FAIL: configuration RPC exposed to client';
  END IF;

  RAISE NOTICE 'OTHER_CARRIERS_SCHEMA_PASS: tables, RLS, FKs, default, RPCs';
END
$qa$;

-- Additional catalog-only regression checks. These do not insert or update data.
-- Missing config row remains Shalom; a manual row must block Shalom registration.
DO $guard_qa$
DECLARE
  guard_count integer;
BEGIN
  SELECT count(*) INTO guard_count
  FROM pg_trigger t
  WHERE t.tgrelid = 'public.order_shipments'::regclass
    AND t.tgname = 'trg_reject_shalom_shipment_for_manual_order'
    AND NOT t.tgisinternal
    AND t.tgenabled IN ('O','A')
    AND (t.tgtype & 1) = 1
    AND (t.tgtype & 2) = 2
    AND (t.tgtype & 4) = 4
    AND t.tgfoid = 'public.reject_shalom_shipment_for_manual_order()'::regprocedure;
  IF guard_count <> 1 THEN
    RAISE EXCEPTION 'MANUAL_GUARD_FAIL: Shalom INSERT protection not enabled';
  END IF;

  SELECT count(*) INTO guard_count
  FROM pg_trigger t
  WHERE t.tgrelid = 'public.order_tracking_modes'::regclass
    AND t.tgname = 'trg_prevent_mode_change_after_manual_packaging'
    AND NOT t.tgisinternal
    AND t.tgenabled IN ('O','A')
    AND (t.tgtype & 1) = 1
    AND (t.tgtype & 2) = 2
    AND (t.tgtype & 16) = 16
    AND t.tgfoid = 'public.prevent_mode_change_after_manual_packaging()'::regprocedure;
  IF guard_count <> 1 THEN
    RAISE EXCEPTION 'MANUAL_GUARD_FAIL: mode lock after packaging not enabled';
  END IF;

  IF has_function_privilege('anon',
     'public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)', 'EXECUTE')
    OR has_function_privilege('authenticated',
     'public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'MANUAL_GUARD_FAIL: manual status mutation exposed to browser roles';
  END IF;

  IF has_table_privilege('anon', 'public.order_manual_carrier_packaging', 'INSERT')
    OR has_table_privilege('authenticated', 'public.order_manual_carrier_packaging', 'INSERT')
    OR has_table_privilege('anon', 'public.order_tracking_modes', 'UPDATE')
    OR has_table_privilege('authenticated', 'public.order_tracking_modes', 'UPDATE')
  THEN
    RAISE EXCEPTION 'MANUAL_GUARD_FAIL: manual mode or packaging direct mutation exposed';
  END IF;

  RAISE NOTICE 'OTHER_CARRIERS_GUARDS_PASS: Shalom guard, packing lock, mutation privileges';
END
$guard_qa$;
