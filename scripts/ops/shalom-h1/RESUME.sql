-- Undo of PAUSE.sql for ONE account. Only releases operator pauses: guides questioned by a contradicting voucher stay suspended.
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -v account=<uuid> -f scripts/ops/shalom-h1/RESUME.sql
UPDATE public.order_shipments SET suspended_at = NULL, suspended_reason = NULL, suspended_document_id = NULL
 WHERE account_id = :'account'::uuid AND suspended_reason = 'operator_pause';
