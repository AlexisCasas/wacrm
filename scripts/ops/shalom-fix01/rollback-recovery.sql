-- SHALOM-FIX-01 data rollback: puts back ONLY the dispatches the reconciliation recorded, from its own audit events, and only while they are still
-- exactly as it left them. Events are append-only: the rollback adds its own. psql -v account=<uuid>
BEGIN;
SET LOCAL lock_timeout = '3s';
WITH e AS (
  SELECT DISTINCT ON (v.detail->>'customer_dispatch_id') v.account_id, v.order_id, v.document_id, v.actor_user_id, v.detail
    FROM public.order_logistics_events v
   WHERE v.account_id = :'account' AND v.detail->>'source' = 'shalom_fix01_reconcile'
   ORDER BY v.detail->>'customer_dispatch_id', v.created_at DESC
), u AS (
  UPDATE public.order_customer_template_dispatches d
     SET status = e.detail->>'previous_status', finished_at = (e.detail->>'previous_finished_at')::timestamptz, error_code = e.detail->>'previous_error_code',
         message_row_id = NULL, wamid = NULL, resolution = NULL, resolved_by = NULL, resolved_at = NULL
    FROM e
   WHERE d.id = (e.detail->>'customer_dispatch_id')::uuid AND d.account_id = e.account_id AND d.status = 'sent'
     AND d.message_row_id = (e.detail->>'message_row_id')::uuid
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.ready_via_voucher_dispatch_id = d.id)
  RETURNING e.account_id, e.order_id, e.document_id, e.actor_user_id, d.id AS dispatch_id
)
INSERT INTO public.order_logistics_events (account_id, order_id, document_id, event_type, outcome, actor_user_id, actor_name, detail)
SELECT account_id, order_id, document_id, 'template_resolved', 'ok', actor_user_id, 'SHALOM-FIX-01 rollback',
       jsonb_build_object('source', 'shalom_fix01_rollback', 'customer_dispatch_id', dispatch_id) FROM u;
COMMIT;
