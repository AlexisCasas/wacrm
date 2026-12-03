-- WACRM-SHALOM-H1 operational pause (manual). Reversibly pauses every live shipment the automation registered for ONE account: no query, alert or customer notice.
-- History and last status are kept. Run as the owner:  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -v account=<uuid> -f scripts/ops/shalom-h1/PAUSE.sql
UPDATE public.order_shipments SET suspended_at = now(), suspended_reason = 'operator_pause'
 WHERE account_id = :'account'::uuid AND identifier_source = 'voucher_auto' AND tracking_state IN ('active', 'requires_attention') AND suspended_at IS NULL;
