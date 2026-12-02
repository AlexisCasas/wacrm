-- ROLLBACK of 20261208000000_order_voucher_drafts.sql (VOUCHER-DRAFTS-01). NOT applied anywhere. Review before use; run in ONE transaction.
--
-- Order of operations for a real rollback:
--   1. Deploy the previous application image first (it never reads draft / discarded rows, so it is safe either way, but it must not call the RPCs).
--   2. Decide what happens to rows in `draft` / `discarded`:  by default they are KEPT as history by moving them to `rejected`
--      (a draft was never reviewed; `rejected` is the closest terminal state the old schema knows). Nothing is deleted.
--   3. Restore the previous constraints, guard and event vocabulary, drop the new functions.
BEGIN;

-- 2. keep the history under a state the old code understands (the guard would refuse the move, so it is disabled for this statement only)
ALTER TABLE public.order_documents DISABLE TRIGGER order_documents_guard;
UPDATE public.order_documents SET status = 'rejected' WHERE kind = 'voucher' AND status IN ('draft', 'discarded');
ALTER TABLE public.order_documents ENABLE TRIGGER order_documents_guard;

-- the new audit events keep their rows: map them to the closest old types before restoring the old CHECK (append-only table: guard disabled once)
ALTER TABLE public.order_logistics_events DISABLE TRIGGER ALL;
UPDATE public.order_logistics_events SET event_type = 'voucher_uploaded' WHERE event_type = 'voucher_draft_saved';
UPDATE public.order_logistics_events SET event_type = 'voucher_rejected' WHERE event_type = 'voucher_draft_discarded';
UPDATE public.order_logistics_events SET event_type = 'voucher_uploaded' WHERE event_type = 'voucher_draft_submitted';
ALTER TABLE public.order_logistics_events ENABLE TRIGGER ALL;

-- 3. new functions
DROP FUNCTION IF EXISTS public.submit_order_voucher_draft(UUID, UUID, UUID, INTEGER);
DROP FUNCTION IF EXISTS public.discard_order_voucher_draft(UUID, UUID, UUID, INTEGER);
DROP FUNCTION IF EXISTS public.order_voucher_draft_transition(UUID, UUID, UUID, TEXT, INTEGER);
DROP FUNCTION IF EXISTS public.save_order_voucher_draft(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT, BOOLEAN);

-- previous constraints
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_draft_shape;
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_voucher_shape;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_voucher_shape CHECK (
  kind <> 'voucher' OR (source = 'upload' AND status IN ('pending_review', 'validated', 'rejected', 'superseded'))
);
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_status_check;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_status_check CHECK (status IN ('pending_review', 'validated', 'rejected', 'superseded', 'active'));
ALTER TABLE public.order_logistics_events DROP CONSTRAINT IF EXISTS order_logistics_events_type_check;
ALTER TABLE public.order_logistics_events ADD CONSTRAINT order_logistics_events_type_check CHECK (event_type IN (
  'voucher_uploaded', 'voucher_associated', 'ocr_started', 'ocr_completed', 'ocr_failed',
  'voucher_corrected', 'voucher_validated', 'voucher_rejected', 'voucher_superseded',
  'packaging_started', 'evidence_selected',
  'template_send_started', 'template_sent', 'template_failed', 'template_uncertain', 'template_resolved',
  'packaging_completed'
));

-- previous guard: re-apply the body of supabase/migrations/20261204000003_order_logistics_model.sql  (CREATE OR REPLACE FUNCTION public.order_documents_guard)
-- from the commit that is live (1719cfd0). It is intentionally NOT pasted here to avoid a second copy that can drift.
COMMIT;
