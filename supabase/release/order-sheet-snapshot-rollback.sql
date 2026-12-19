-- Revert the code FIRST (the previous exporter ignores the snapshot table). This stops capturing; it keeps the snapshots as evidence.
BEGIN;
DROP TRIGGER IF EXISTS order_sheet_snapshot_capture ON public.order_confirmations;
DROP FUNCTION IF EXISTS public.order_sheet_snapshot_capture();
DROP FUNCTION IF EXISTS public.order_sheet_snapshot_historical(UUID);
COMMIT;
