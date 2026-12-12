-- Fails when any of the five F3-01B.1 indexes is missing or INVALID (an interrupted CREATE INDEX CONCURRENTLY). Read-only.
DO $$
DECLARE v_bad TEXT;
BEGIN
  SELECT string_agg(n.name || ':' || COALESCE(i.indisvalid::text, 'missing') || ':' || COALESCE(i.indisready::text, '-'), ', ') INTO v_bad
    FROM (VALUES ('order_documents_detect_ocr_failed_idx'), ('order_template_dispatches_detect_failed_idx'),
                 ('order_customer_template_dispatches_detect_failed_idx'), ('order_shipment_voucher_messages_detect_failed_idx'),
                 ('order_shipment_messages_detect_failed_idx')) n(name)
    LEFT JOIN pg_class c ON c.relname = n.name AND c.relnamespace = 'public'::regnamespace
    LEFT JOIN pg_index i ON i.indexrelid = c.oid
   WHERE i.indisvalid IS DISTINCT FROM TRUE OR i.indisready IS DISTINCT FROM TRUE;
  IF v_bad IS NOT NULL THEN RAISE EXCEPTION 'INVALID_OR_MISSING_INDEX: %', v_bad; END IF;
  IF EXISTS (SELECT 1 FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE NOT i.indisvalid AND c.relnamespace = 'public'::regnamespace) THEN
    RAISE EXCEPTION 'INVALID_INDEX_IN_PUBLIC';
  END IF;
  RAISE NOTICE 'LOGISTICS_DETECTION_INDEXES=PASS';
END $$;
