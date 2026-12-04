-- ============================================================
-- 20261210000001_logistics_detection_indexes
--
-- Fase 3 · F3-01B.1: the five partial indexes the hardened detection reads (moved out of 20261210000000 so they do not block writes).
-- CREATE INDEX CONCURRENTLY cannot run inside a transaction block: apply this file WITHOUT `psql -1` / `--single-transaction` (the Supabase CLI executes
-- it statement by statement; verified on disposable CI, run 47365111125). One statement per index, nothing else in the file.
-- An interrupted CONCURRENTLY build leaves an INVALID index that IF NOT EXISTS would skip: after applying, run supabase/ci/logistics-detection-indexes-check.sql
-- (fails on any invalid index) and DROP + recreate an invalid one. Additive; no rule, switch or data change.
-- ============================================================

CREATE INDEX CONCURRENTLY IF NOT EXISTS order_documents_detect_ocr_failed_idx ON public.order_documents (account_id)
  WHERE kind = 'voucher' AND status = 'pending_review' AND ocr_status = 'failed';

CREATE INDEX CONCURRENTLY IF NOT EXISTS order_template_dispatches_detect_failed_idx ON public.order_template_dispatches (account_id)
  WHERE status = 'failed';

CREATE INDEX CONCURRENTLY IF NOT EXISTS order_customer_template_dispatches_detect_failed_idx ON public.order_customer_template_dispatches (account_id)
  WHERE status = 'failed';

CREATE INDEX CONCURRENTLY IF NOT EXISTS order_shipment_voucher_messages_detect_failed_idx ON public.order_shipment_voucher_messages (account_id)
  WHERE status = 'failed';

CREATE INDEX CONCURRENTLY IF NOT EXISTS order_shipment_messages_detect_failed_idx ON public.order_shipment_messages (account_id)
  WHERE status = 'failed' AND next_attempt_at IS NULL;
