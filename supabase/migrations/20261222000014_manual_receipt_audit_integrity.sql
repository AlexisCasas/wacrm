-- WACRM / Otras agencias: enforce tenant/order ownership in receipt audit history.
-- Additive to manual-carrier tables only; no Shalom, payments, OCR or messaging changes.
-- NOT APPLIED. Local PostgreSQL/RLS QA mandatory before any deployment.
BEGIN;

-- Audit events currently reference the dispatch UUID only. A composite unique
-- key allows PostgreSQL to reject events that claim a different account/order.
CREATE UNIQUE INDEX IF NOT EXISTS manual_carrier_receipt_dispatch_id_account_order_uq
  ON public.order_manual_carrier_receipt_dispatches(id, account_id, order_id);

ALTER TABLE public.order_manual_carrier_receipt_resolution_events
  ADD CONSTRAINT manual_receipt_resolution_dispatch_owner_fk
  FOREIGN KEY (dispatch_id, account_id, order_id)
  REFERENCES public.order_manual_carrier_receipt_dispatches(id, account_id, order_id);

ALTER TABLE public.order_manual_receipt_interruption_events
  ADD CONSTRAINT manual_receipt_interruption_dispatch_owner_fk
  FOREIGN KEY (dispatch_id, account_id, order_id)
  REFERENCES public.order_manual_carrier_receipt_dispatches(id, account_id, order_id);

ALTER TABLE public.order_manual_receipt_claim_cancellations
  ADD CONSTRAINT manual_receipt_claim_cancel_dispatch_owner_fk
  FOREIGN KEY (dispatch_id, account_id, order_id)
  REFERENCES public.order_manual_carrier_receipt_dispatches(id, account_id, order_id);

-- Keep existing single-column constraints in place to avoid rewriting existing
-- business data. PostgreSQL verifies all existing rows on constraint creation.
COMMIT;
