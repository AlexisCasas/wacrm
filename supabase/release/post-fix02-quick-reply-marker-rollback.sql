-- RECOVERY SQL (not a migration). Removes the quick-reply payment marker feature. Safe: nothing else depends on it.
-- Refuses if any quick reply is flagged, so the owner decides first (unflag in Settings, or accept the loss).
BEGIN;
SET LOCAL lock_timeout = '3s'; SET LOCAL statement_timeout = '15s';
DO $$
DECLARE n bigint;
BEGIN
  -- Re-executable: after a first run the column no longer exists, so only then is there nothing to check.
  IF EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'quick_replies' AND column_name = 'mark_payment_pending') THEN
    EXECUTE 'SELECT count(*) FROM public.quick_replies WHERE mark_payment_pending' INTO n;
    IF n > 0 THEN
      RAISE EXCEPTION 'POSTFIX02_ROLLBACK_REFUSED: flagged quick replies exist' USING ERRCODE = 'P0001';
    END IF;
  END IF;
END $$;
DROP TRIGGER IF EXISTS trg_quick_replies_guard_payment_marker ON public.quick_replies;
DROP FUNCTION IF EXISTS public.quick_replies_guard_payment_marker();
ALTER TABLE public.quick_replies DROP CONSTRAINT IF EXISTS quick_replies_payment_marker_text_only;
ALTER TABLE public.quick_replies DROP COLUMN IF EXISTS mark_payment_pending;
COMMIT;
