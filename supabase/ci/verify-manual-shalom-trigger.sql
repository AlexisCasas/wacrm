-- Synthetic, read-only catalog assertion for isolated GitHub SQL QA.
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

  RAISE NOTICE 'MANUAL_SHALOM_TRIGGER_PASS';
END;
$guard_qa$;
