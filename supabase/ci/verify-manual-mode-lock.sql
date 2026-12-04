-- Synthetic, read-only catalog assertion for isolated GitHub SQL QA.
DO $guard_qa$
DECLARE
  guard_count integer;
BEGIN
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

  RAISE NOTICE 'MANUAL_PACKING_LOCK_PASS';
END;
$guard_qa$;
