-- Run ONCE after migration 20270208000000, as the database owner, with psql -v ON_ERROR_STOP=1. Safe to run again.
-- The rows of these three orders were already corrected in the sheet; this gives the export and the reconciliation the same truth.
BEGIN;
SELECT left(id::text, 8) AS pedido, public.order_sheet_snapshot_historical(id) AS resultado
  FROM unnest(ARRAY['99c21ab6-cd91-4b9f-a4b8-83a3e0575029', 'e5e68cc7-8212-41a2-9ddc-5bffe77367d2', 'b5aac0f9-2b13-4480-ae71-7c4f71f5cebb']::uuid[]) AS id;
SELECT left(order_id::text, 8) AS pedido, order_data->>'product' AS producto, order_data->>'quantity' AS cantidad, order_data->>'price' AS total
  FROM public.order_sheet_snapshots WHERE source = 'historical_correction' ORDER BY 1;
COMMIT;
