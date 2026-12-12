-- FIN-07A/B/C + FIN-08 (V2): read-only manifest, before or after FIN-06 integration. V2 holds every order without physical delivery for a separate review (owner decision 2026-12-12)
-- and reports whether the installed schema can store an UNKNOWN collection date (order_payments.paid_at_precision).
-- psql -X -qAt -v ON_ERROR_STOP=1 -v account_id=... -v closed_before=... -v pen_verified=false -f ...
-- closed_before is a strict cutoff of ORIGINAL closures, not a historical database snapshot.
\set ON_ERROR_STOP on
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL statement_timeout = '120s';
SET LOCAL lock_timeout = '5s';
SELECT to_regclass('public.fin06_order_events') IS NOT NULL AS has_lifecycle \gset
\if :has_lifecycle
  \set lifecycle_expr 'EXISTS(SELECT 1 FROM public.fin06_order_events e WHERE e.account_id=c.account_id AND e.order_id=c.order_id)'
\else
  \set lifecycle_expr 'false'
\endif
-- Explicit scope; invalid account/cutoff/boolean fail, no default to all accounts.
WITH params AS (
 SELECT :'account_id'::uuid AS account_id, :'closed_before'::timestamptz AS closed_before,
        :'pen_verified'::boolean AS pen_verified, transaction_timestamp() AS audit_at
), scope AS (
 SELECT p.*, EXISTS(SELECT 1 FROM public.accounts a WHERE a.id=p.account_id) AS account_exists,
   coalesce((SELECT s.order_payments_enabled FROM public.order_payment_settings s WHERE s.account_id=p.account_id),false) AS payments_enabled,
   coalesce((SELECT s.logistics_mvp_enabled FROM public.order_integration_settings s WHERE s.account_id=p.account_id),false) AS logistics_enabled
 FROM params p
), facts AS (
 SELECT c.order_id,c.account_id,c.closed_at,c.closed_by,c.routing_result,
   o.price AS total, NULLIF(upper(btrim(to_jsonb(o)->>'currency')),'') AS order_currency,
   f.version AS financial_version,f.paid_confirmed AS projected_paid,f.financial_status,f.paid_at AS financial_paid_at,
   pay.confirmed AS ledger_paid,pay.recorded,pay.currency_mismatch,pay.ledger_hash,pay.contradictory,
   CASE WHEN f.order_id IS NULL THEN NULL ELSE greatest(o.price-pay.confirmed,0) END AS balance,
   q.pen_verified,q.payments_enabled,q.logistics_enabled,
   (:lifecycle_expr) AS lifecycle_event_present,
   EXISTS(SELECT 1 FROM public.order_cancellations x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS cancelled,
   EXISTS(SELECT 1 FROM public.confirmed_order_list_exclusions x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS excluded,
   EXISTS(SELECT 1 FROM public.order_total_corrections x WHERE x.account_id=c.account_id AND x.order_id=c.order_id AND x.created_at>=c.closed_at) AS total_corrected,
   EXISTS(SELECT 1 FROM public.order_payment_events x WHERE x.account_id=c.account_id AND x.order_id=c.order_id AND x.created_at>=c.closed_at AND x.event_type IN ('payment_voided','payment_corrected','payment_rejected','finalization_revoked_after_return')) AS later_financial_event,
   EXISTS(SELECT 1 FROM public.order_cancellation_refunds x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS refund_history,
   EXISTS(SELECT 1 FROM public.order_advance_decisions x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS advance_decision_history,
   EXISTS(SELECT 1 FROM public.late_cancellation_requests x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS late_cancel_history,
   EXISTS(SELECT 1 FROM public.non_pickup_cases x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS non_pickup_history,
   EXISTS(SELECT 1 FROM public.non_pickup_recovered_units x WHERE x.account_id=c.account_id AND x.order_id=c.order_id) AS recovered_unit_history,
   EXISTS(SELECT 1 FROM public.order_logistics x JOIN public.order_documents d ON d.id=x.voucher_document_id AND d.account_id=x.account_id AND d.order_id=x.order_id
          WHERE x.account_id=c.account_id AND x.order_id=c.order_id AND d.kind='voucher' AND d.status='validated') AS voucher_validated,
   s.id AS shipment_id,s.identifier_version,s.tracking_state,s.logistic_status,s.stop_reason,s.next_poll_at,s.claim_token,s.lease_until,s.suspended_at,
   EXISTS(SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id=c.account_id AND d.order_id=c.order_id) AS manual_delivered,
   EXISTS(SELECT 1 FROM public.order_tracking_modes m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.tracking_mode='manual') AS manual_tracking,
   inc.ordinary_open,inc.independent_open,inc.incident_hash,
   (SELECT count(*) FROM public.order_shipment_alerts a WHERE a.account_id=c.account_id AND a.order_id=c.order_id AND a.status<>'resolved') AS open_shipment_alerts,
   (SELECT count(*) FROM public.shalom_no_pickup_detections a WHERE a.account_id=c.account_id AND a.order_id=c.order_id AND a.cleared_at IS NULL) AS open_pickup_detections,
   (SELECT count(*) FROM public.order_shipment_messages m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.status IN ('pending','claimed','failed')) AS suppress_shipment_messages,
   (SELECT count(*) FROM public.order_shipment_voucher_messages m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.status IN ('claimed','failed')) AS suppress_voucher_messages,
   (SELECT count(*) FROM public.shalom_pickup_notices m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.status IN ('blocked','pending','claimed','failed')) AS suppress_pickup_notices,
   ((SELECT count(*) FROM public.order_shipment_messages m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.status IN ('sending','uncertain'))+
    (SELECT count(*) FROM public.order_shipment_voucher_messages m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.status IN ('sending','uncertain'))+
    (SELECT count(*) FROM public.shalom_pickup_notices m WHERE m.account_id=c.account_id AND m.order_id=c.order_id AND m.status IN ('sending','uncertain'))) AS ambiguous_messages
 FROM scope q JOIN public.order_admin_closures c ON c.account_id=q.account_id AND c.closed_at<q.closed_before
 JOIN public.order_confirmations o ON o.account_id=c.account_id AND o.id=c.order_id
 LEFT JOIN public.order_financials f ON f.account_id=c.account_id AND f.order_id=c.order_id
 LEFT JOIN public.order_shipments s ON s.account_id=c.account_id AND s.order_id=c.order_id
 CROSS JOIN LATERAL (
   SELECT coalesce(sum(p.amount) FILTER(WHERE p.status='confirmed'),0)::numeric(12,2) AS confirmed,
     count(*) FILTER(WHERE p.status='recorded') AS recorded,
     coalesce(bool_or(p.currency IS DISTINCT FROM 'PEN'),false) AS currency_mismatch,
     coalesce(bool_or(p.voided_at>=c.closed_at OR p.rejected_at>=c.closed_at OR (p.supersedes_payment_id IS NOT NULL AND p.created_at>=c.closed_at)),false) AS contradictory,
     encode(sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(p.id,p.row_version,p.amount,p.currency,p.status,p.source,p.paid_at,p.confirmed_at,p.voided_at,p.rejected_at) ORDER BY p.id),'[]'::jsonb)::text,'UTF8')),'hex') AS ledger_hash
   FROM public.order_payments p WHERE p.account_id=c.account_id AND p.order_id=c.order_id
 ) pay
 CROSS JOIN LATERAL (
   SELECT count(*) FILTER(WHERE i.status<>'resolved' AND i.type_code IN ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14')) AS ordinary_open,
     count(*) FILTER(WHERE i.status<>'resolved' AND i.type_code NOT IN ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14')) AS independent_open,
     encode(sha256(convert_to(coalesce(jsonb_agg(jsonb_build_array(i.id,i.row_version,i.type_code,i.status) ORDER BY i.id),'[]'::jsonb)::text,'UTF8')),'hex') AS incident_hash
   FROM public.logistics_incidents i WHERE i.account_id=c.account_id AND (i.order_id=c.order_id OR (i.subject_kind='document' AND EXISTS(SELECT 1 FROM public.order_documents d WHERE d.account_id=c.account_id AND d.order_id=c.order_id AND d.id=i.subject_id)))
 ) inc
), reasons AS (
 SELECT f.*,array_remove(ARRAY[
   CASE WHEN lifecycle_event_present THEN 'v2_lifecycle_excluded' END,
   CASE WHEN cancelled THEN 'cancelled' END, CASE WHEN excluded THEN 'list_excluded' END,
   CASE WHEN NOT payments_enabled OR NOT logistics_enabled THEN 'feature_disabled' END,
   CASE WHEN NOT voucher_validated THEN 'voucher_not_validated_now' END,
   CASE WHEN financial_version IS NULL THEN 'not_tracked' END,
   CASE WHEN total IS NULL OR total<=0 OR total>9999999.99 OR total='NaN'::numeric THEN 'invalid_total' END,
   CASE WHEN projected_paid IS DISTINCT FROM ledger_paid OR financial_status IS DISTINCT FROM CASE WHEN ledger_paid=0 THEN 'unpaid' WHEN ledger_paid>=total THEN 'paid' ELSE 'partially_paid' END THEN 'financial_inconsistent' END,
   CASE WHEN ledger_paid>total THEN 'overpayment_review' END,
   CASE WHEN recorded>0 THEN 'payment_under_review' END,
   CASE WHEN total_corrected OR contradictory OR later_financial_event THEN 'post_close_financial_change' END,
   CASE WHEN currency_mismatch OR (order_currency IS NOT NULL AND order_currency<>'PEN') THEN 'currency_conflict' END,
   CASE WHEN balance>0 AND order_currency IS NULL AND NOT pen_verified THEN 'pen_scope_unverified' END,
   CASE WHEN refund_history OR advance_decision_history THEN 'refund_or_advance_history' END,
   CASE WHEN late_cancel_history OR non_pickup_history OR recovered_unit_history OR independent_open>0 THEN 'independent_workflow_review' END,
   CASE WHEN ambiguous_messages>0 THEN 'inflight_or_uncertain_message' END,
   CASE WHEN claim_token IS NOT NULL OR lease_until IS NOT NULL THEN 'shipment_claim_present' END,
   CASE WHEN NOT (coalesce(tracking_state='delivered',false) OR coalesce(logistic_status='delivered',false) OR manual_delivered) THEN 'no_physical_delivery_review' END,
   CASE WHEN (tracking_state='delivered' OR logistic_status='delivered' OR manual_delivered) AND (next_poll_at IS NOT NULL OR tracking_state IN ('active','requires_attention')) THEN 'delivery_tracking_inconsistent' END
 ]::text[],NULL) AS blockers
 FROM facts f
), decisions AS (
 SELECT r.*,CASE WHEN cardinality(blockers)>0 THEN 'hold'
    WHEN balance>0 THEN 'reconcile_balance'
    ELSE 'no_new_payment' END AS payment_action,
   CASE WHEN cardinality(blockers)>0 THEN 'hold'
    WHEN tracking_state IN ('active','requires_attention') THEN 'stop'
    WHEN shipment_id IS NULL THEN 'no_shipment'
    ELSE 'preserve' END AS tracking_action
 FROM reasons r
), manifest AS (
 SELECT order_id, payment_action,tracking_action,balance,tracking_state,logistic_status,manual_delivered,shipment_id,next_poll_at,ordinary_open,blockers,
   jsonb_build_object('order_id',order_id,'closed_at',closed_at,'closed_by',closed_by,'original_routing_result',routing_result,
    'total',total::text,'ledger_hash',ledger_hash,'ledger_paid',ledger_paid::text,'projected_paid',projected_paid::text,'balance',balance::text,
    'financial_status',financial_status,'financial_version',financial_version,'payment_action',payment_action,'tracking_action',tracking_action,
    'date_of_collection',NULL,'requires_unknown_date_support',payment_action='reconcile_balance',
    'tracking_state',tracking_state,'last_carrier_status',logistic_status,'manual_delivery',manual_delivered,'manual_tracking',manual_tracking,
    'next_poll_at',next_poll_at,'ordinary_incidents_open',ordinary_open,'open_shipment_alerts',open_shipment_alerts,
    'open_pickup_detections',open_pickup_detections,'pending_shipment_messages',suppress_shipment_messages,
    'pending_voucher_messages',suppress_voucher_messages,'pending_pickup_notices',suppress_pickup_notices,'blockers',blockers,
    'fingerprint',encode(sha256(convert_to(to_jsonb(d)::text,'UTF8')),'hex')) AS item
 FROM decisions d
)
SELECT jsonb_build_object(
 'schema','FIN07_DRY_RUN_V2','mode','read_only','apply_allowed',false,
 'account_id',q.account_id,'account_exists',q.account_exists,'closed_before',q.closed_before,'audit_at',q.audit_at,
 'pen_verified',q.pen_verified,'payment_model_currency','PEN','payments_enabled',q.payments_enabled,'logistics_enabled',q.logistics_enabled,
 'lifecycle_schema',:'has_lifecycle'::boolean,
 'summary',jsonb_build_object(
  'closures',count(m.order_id),'held',count(*) FILTER(WHERE m.payment_action='hold'),
  'held_no_physical_delivery',count(*) FILTER(WHERE 'no_physical_delivery_review'=ANY(m.blockers)),
  'unknown_date_support',EXISTS(SELECT 1 FROM information_schema.columns c WHERE c.table_schema='public' AND c.table_name='order_payments' AND c.column_name='paid_at_precision'),
  'eligible_balance_orders',count(*) FILTER(WHERE m.payment_action='reconcile_balance'),
  'eligible_balance_PEN',coalesce(sum(m.balance) FILTER(WHERE m.payment_action='reconcile_balance'),0)::numeric(12,2)::text,
  'no_new_payment',count(*) FILTER(WHERE m.payment_action='no_new_payment'),
  'active_to_stop',count(*) FILTER(WHERE m.tracking_action='stop' AND m.tracking_state='active'),
  'attention_to_stop',count(*) FILTER(WHERE m.tracking_action='stop' AND m.tracking_state='requires_attention'),
  'no_shipment',count(*) FILTER(WHERE m.order_id IS NOT NULL AND m.shipment_id IS NULL),
  'physically_delivered',count(*) FILTER(WHERE m.logistic_status='delivered' OR m.tracking_state='delivered' OR m.manual_delivered),
  'without_physical_delivery',count(*) FILTER(WHERE m.order_id IS NOT NULL AND NOT(coalesce(m.logistic_status='delivered',false) OR coalesce(m.tracking_state='delivered',false) OR m.manual_delivered)),
  'ordinary_incidents_eligible',coalesce(sum(m.ordinary_open) FILTER(WHERE m.payment_action<>'hold'),0),
  'all_account_active', (SELECT count(*) FROM public.order_shipments s WHERE s.account_id=q.account_id AND s.tracking_state='active'),
  'all_account_delivered_with_next_poll', (SELECT count(*) FROM public.order_shipments s WHERE s.account_id=q.account_id AND (s.logistic_status='delivered' OR s.tracking_state='delivered') AND s.next_poll_at IS NOT NULL)
 ),
 'rows',coalesce(jsonb_agg(m.item ORDER BY m.order_id) FILTER(WHERE m.order_id IS NOT NULL),'[]'::jsonb)
)::text
FROM scope q LEFT JOIN manifest m ON true
GROUP BY q.account_id,q.account_exists,q.closed_before,q.audit_at,q.pen_verified,q.payments_enabled,q.logistics_enabled;
ROLLBACK;
