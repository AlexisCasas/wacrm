-- H3 production-compatible preliminary inventory. No H1/H2 objects required.
-- Execute only as an authorized operator, with the explicit account UUID.
-- No names, telephone numbers, full guide, UUIDs or secret values in output.
\set ON_ERROR_STOP on
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout = '45s';
SET LOCAL lock_timeout = '2s';
WITH scope AS (SELECT :'account'::uuid AS account_id),
flags AS (
 SELECT EXISTS(SELECT 1 FROM public.accounts a WHERE a.id=p.account_id) AS account_exists,
 COALESCE(i.logistics_mvp_enabled,false) AS logistics_enabled,
 COALESCE(t.shalom_tracking_enabled,false) AS tracking_enabled,
 COALESCE((to_jsonb(t)->>'shalom_auto_register_from_voucher')::boolean,false) AS auto_register_enabled,
 t.credentials_paused_until,i.confirmed_orders_visible_from
 FROM scope p LEFT JOIN public.order_integration_settings i USING(account_id)
 LEFT JOIN public.order_shipment_settings t USING(account_id)
),
vouchers AS (
 SELECT d.id AS document_id,d.order_id,d.account_id,l.status AS logistics_status,
 btrim(COALESCE(d.reviewed_data->>'shalom_number','')) AS number,
 upper(btrim(COALESCE(d.reviewed_data->>'shalom_code',''))) AS code,
 o.confirmed_at,
 s.id AS shipment_id,s.tracking_state,s.tracking_number,s.tracking_code,s.identifier_source,
 (to_jsonb(s)->>'suspended_at') IS NOT NULL AS suspended,
 EXISTS(SELECT 1 FROM public.order_cancellations c WHERE c.order_id=d.order_id AND c.account_id=d.account_id) AS cancelled,
 EXISTS(SELECT 1 FROM public.order_finalizations f WHERE f.order_id=d.order_id AND f.account_id=d.account_id AND f.cleared_at IS NULL) AS finalized,
 EXISTS(SELECT 1 FROM public.order_manual_deliveries m WHERE m.order_id=d.order_id AND m.account_id=d.account_id) AS manually_delivered,
 EXISTS(SELECT 1 FROM public.confirmed_order_list_exclusions e WHERE e.order_id=d.order_id AND e.account_id=d.account_id) AS list_excluded
 FROM public.order_documents d JOIN scope p USING(account_id)
 LEFT JOIN public.order_logistics l ON l.account_id=d.account_id AND l.order_id=d.order_id AND l.voucher_document_id=d.id
 LEFT JOIN public.order_confirmations o ON o.account_id=d.account_id AND o.id=d.order_id
 LEFT JOIN public.order_shipments s ON s.account_id=d.account_id AND s.order_id=d.order_id
 WHERE d.kind='voucher' AND d.status='validated'
),
classified AS (
 SELECT v.*, CASE
 WHEN logistics_status IS NULL OR confirmed_at IS NULL THEN 'unlinked_validated_voucher'
 WHEN NOT f.logistics_enabled OR NOT f.tracking_enabled THEN 'account_disabled'
 WHEN cancelled THEN 'cancelled'
 WHEN finalized THEN 'finalized'
 WHEN manually_delivered THEN 'manually_delivered'
 WHEN list_excluded THEN 'list_excluded'
 WHEN number='' OR code='' THEN 'identifiers_missing'
 WHEN number !~ '^[0-9]{6,12}$' OR code !~ '^[A-Z0-9]{3,6}$' THEN 'identifiers_invalid'
 WHEN suspended THEN 'suspended_review'
 WHEN tracking_state='stopped' OR (tracking_state='delivered' AND (tracking_number,tracking_code) IS DISTINCT FROM (number,code)) THEN 'tracking_closed'
 WHEN EXISTS (SELECT 1 FROM vouchers x WHERE x.order_id<>v.order_id AND x.number=v.number AND x.code=v.code AND x.logistics_status IS NOT NULL AND NOT x.cancelled)
   OR EXISTS (SELECT 1 FROM public.order_shipments x WHERE x.account_id=v.account_id AND x.order_id<>v.order_id AND x.tracking_number=v.number AND x.tracking_code=v.code AND x.tracking_state<>'stopped' AND NOT EXISTS(SELECT 1 FROM public.order_cancellations c WHERE c.account_id=x.account_id AND c.order_id=x.order_id)) THEN 'guide_in_use_review'
 WHEN shipment_id IS NOT NULL AND (tracking_number,tracking_code)=(number,code) THEN 'already_tracked'
 WHEN shipment_id IS NOT NULL AND identifier_source<>'voucher_auto' THEN 'identifier_conflict'
 WHEN EXISTS(SELECT 1 FROM public.order_documents x WHERE x.account_id=v.account_id AND x.order_id=v.order_id AND x.kind='voucher' AND x.status='pending_review' AND btrim(COALESCE(x.reviewed_data->>'shalom_number','')) ~ '^[0-9]{6,12}$' AND upper(btrim(COALESCE(x.reviewed_data->>'shalom_code',''))) ~ '^[A-Z0-9]{3,6}$' AND (btrim(x.reviewed_data->>'shalom_number'),upper(btrim(x.reviewed_data->>'shalom_code'))) IS DISTINCT FROM (v.number,v.code)) THEN 'voucher_conflict'
 WHEN shipment_id IS NULL THEN 'candidate_register'
 ELSE 'candidate_correct_review'
 END AS outcome,
 COALESCE(v.confirmed_at<f.confirmed_orders_visible_from,false) AS before_cutoff
 FROM vouchers v CROSS JOIN flags f
),
shipment_scope AS (
 SELECT s.*, (to_jsonb(s)->>'suspended_at') IS NOT NULL AS suspended FROM public.order_shipments s JOIN scope p USING(account_id)
),
poll_scope AS (
 SELECT q.* FROM public.order_shipment_polls q JOIN scope p USING(account_id) WHERE q.started_at>=now()-interval '7 days'
)
SELECT jsonb_build_object(
 'observed_at',now(),'transaction_read_only',current_setting('transaction_read_only'),
 'inventory_type','preliminary_not_apply_authorization',
 'flags',(SELECT to_jsonb(f) FROM flags f),
 'validated_total',(SELECT count(*) FROM vouchers),
 'classified_total',(SELECT count(*) FROM classified),
 'without_shipment',(SELECT count(*) FROM vouchers WHERE shipment_id IS NULL),
 'before_visibility_cutoff',(SELECT count(*) FROM classified WHERE before_cutoff),
 'outcomes',COALESCE((SELECT jsonb_object_agg(outcome,n) FROM (SELECT outcome,count(*) n FROM classified GROUP BY outcome) x),'{}'::jsonb),
 'logistics_status',COALESCE((SELECT jsonb_object_agg(status,n) FROM (SELECT COALESCE(logistics_status,'unlinked') AS status,count(*) n FROM vouchers GROUP BY 1) x),'{}'::jsonb),
 'existing_shipments',COALESCE((SELECT jsonb_object_agg(tracking_state,n) FROM (SELECT tracking_state,count(*) n FROM shipment_scope GROUP BY 1) x),'{}'::jsonb),
 'active_due',(SELECT count(*) FROM shipment_scope WHERE tracking_state='active' AND NOT suspended AND next_poll_at<=now()),
 'suspended',(SELECT count(*) FROM shipment_scope WHERE suspended),
 'duplicate_existing_groups',(SELECT count(*) FROM (SELECT tracking_number,tracking_code FROM shipment_scope WHERE tracking_state<>'stopped' GROUP BY 1,2 HAVING count(*)>1) x),
 'last_success_at',(SELECT max(last_success_at) FROM shipment_scope),
 'polls_7d',jsonb_build_object('total',(SELECT count(*) FROM poll_scope),'applied_ok',(SELECT count(*) FROM poll_scope WHERE applied AND outcome='ok'),
 'last_attempt',(SELECT max(started_at) FROM poll_scope),
 'latency_p95_ms',(SELECT percentile_disc(0.95) WITHIN GROUP(ORDER BY latency_ms) FROM poll_scope WHERE latency_ms IS NOT NULL),
 'latency_success_p95_ms',(SELECT percentile_disc(0.95) WITHIN GROUP(ORDER BY latency_ms) FROM poll_scope WHERE outcome='ok' AND latency_ms IS NOT NULL),
 'outcomes',COALESCE((SELECT jsonb_object_agg(outcome,n) FROM (SELECT outcome,count(*) n FROM poll_scope GROUP BY 1) x),'{}'::jsonb)),
 'customer_messages',COALESCE((SELECT jsonb_object_agg(kind||':'||status,n) FROM (SELECT kind,status,count(*) n FROM public.order_shipment_messages JOIN scope USING(account_id) GROUP BY 1,2) x),'{}'::jsonb),
 'voucher_messages',COALESCE((SELECT jsonb_object_agg(status,n) FROM (SELECT status,count(*) n FROM public.order_shipment_voucher_messages JOIN scope USING(account_id) GROUP BY 1) x),'{}'::jsonb)
)::text;
ROLLBACK;
