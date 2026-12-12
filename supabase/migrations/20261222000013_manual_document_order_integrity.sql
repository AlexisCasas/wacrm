-- WACRM / Otras agencias / integrity-only hardening for manual shipping receipts.
-- Never modifies Shalom tables, messages, vouchers, payments, OCR, or poller.
-- GitHub staging only: DO NOT apply without isolated PostgreSQL QA and approval.
BEGIN;

-- A receipt belongs to exactly one (account, order), even when a privileged
-- caller accidentally bypasses the server-side RPC checks.
CREATE UNIQUE INDEX IF NOT EXISTS manual_carrier_documents_id_account_order_uq
  ON public.order_manual_carrier_documents(id, account_id, order_id);

-- The foundation FK was id-only. Strengthen it to prevent a packing record
-- from referencing a receipt associated with another order or account.
ALTER TABLE public.order_manual_carrier_packaging
  DROP CONSTRAINT IF EXISTS manual_carrier_packaging_document_fk;
ALTER TABLE public.order_manual_carrier_packaging
  ADD CONSTRAINT manual_carrier_packaging_document_fk
  FOREIGN KEY (receipt_document_id, account_id, order_id)
  REFERENCES public.order_manual_carrier_documents(id, account_id, order_id);

-- The outbound receipt ledger must also refer to a document of its own
-- account and order. No existing dispatch rows are rewritten.
ALTER TABLE public.order_manual_carrier_receipt_dispatches
  DROP CONSTRAINT IF EXISTS manual_carrier_receipt_dispatch_document_fk;
ALTER TABLE public.order_manual_carrier_receipt_dispatches
  ADD CONSTRAINT manual_carrier_receipt_dispatch_document_fk
  FOREIGN KEY (document_id, account_id, order_id)
  REFERENCES public.order_manual_carrier_documents(id, account_id, order_id);

COMMIT;
