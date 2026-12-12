-- OLVA-FIX-02 RECOVERY SQL (not a migration: never placed in supabase/migrations).
-- FIX-02 replaces NO existing function: start_manual_carrier_packaging and claim_manual_packaging_dispatch
-- keep their exact production definitions. The only change to an existing object is the status CHECK
-- of public.order_manual_carrier_packaging, widened with 'restarted'. This script restores the pre-FIX-02 CHECK:
--   manual_carrier_packaging_status_check = ('packing','processed','finalized')
-- The ADDITIVE FIX-02 tables, guard triggers and withdraw/restart/reopen functions are KEPT (no DROP): they hold the audit
-- history and are never called by the previous image. Refuses to run while any packaging row is 'restarted'
-- (the old CHECK would reject it): reopen those orders first (choose a receipt) or keep the FIX-02 CHECK.
-- Run with:  PGOPTIONS='-c lock_timeout=3s -c statement_timeout=60s' psql -v ON_ERROR_STOP=1 -f olva-fix02-rollback.sql
BEGIN;
DO $r$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_manual_carrier_packaging WHERE status = 'restarted') THEN
    RAISE EXCEPTION 'FIX02_ROLLBACK_REFUSED: packaging rows in status restarted exist';
  END IF;
END
$r$;
ALTER TABLE public.order_manual_carrier_packaging DROP CONSTRAINT IF EXISTS manual_carrier_packaging_status_check;
ALTER TABLE public.order_manual_carrier_packaging
  ADD CONSTRAINT manual_carrier_packaging_status_check CHECK (status IN ('packing','processed','finalized'));
COMMIT;
