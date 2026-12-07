-- SHALOM-FIX-01 · READ-ONLY preview of the reconciliation (usable BEFORE the migration exists). Same rules as reconcile_order_customer_templates.
-- psql -v account=<uuid> -v since=<timestamptz> -v until=<timestamptz>   (run with default_transaction_read_only=on)
WITH d AS (
  SELECT x.* FROM public.order_customer_template_dispatches x
   WHERE x.account_id = :'account' AND x.status IN ('claimed', 'sending', 'uncertain')
     AND x.created_at >= :'since' AND x.created_at < :'until'
), c AS (
  SELECT d.id AS did, m.id AS mid
    FROM d JOIN public.messages m
      ON m.conversation_id = d.conversation_id AND m.template_name = d.template_name AND m.content_type = 'template'
     AND m.sender_type = 'agent' AND m.sender_id = d.actor_user_id
     AND m.created_at >= d.sending_at - interval '5 seconds' AND m.created_at < d.sending_at + interval '2 minutes'
   WHERE NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches o WHERE o.message_row_id = m.id)
), shared AS (
  SELECT c.mid FROM c GROUP BY c.mid HAVING count(*) > 1
), a AS (
  SELECT c.did, count(*) AS n, min(c.mid::text)::uuid AS mid, bool_or(c.mid IN (SELECT s.mid FROM shared s)) AS is_shared
    FROM c GROUP BY c.did
), k AS (
  SELECT d.id, d.order_id, d.kind, d.status, m.status AS message_status,
         CASE
           WHEN d.status <> 'uncertain' AND COALESCE(d.sending_at, d.claimed_at) > now() - interval '10 minutes' THEN 'in_flight'
           WHEN EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.account_id = d.account_id AND t.order_id = d.order_id AND t.tracking_mode <> 'shalom') THEN 'other_agency'
           WHEN EXISTS (SELECT 1 FROM public.order_cancellations x WHERE x.account_id = d.account_id AND x.order_id = d.order_id) THEN 'cancelled_order'
           WHEN d.sending_at IS NULL THEN 'never_sent'
           WHEN a.n IS NULL THEN 'no_evidence'
           WHEN a.n > 1 OR a.is_shared THEN 'ambiguous'
           WHEN m.status = 'failed' THEN 'delivery_failed'
           WHEN m.message_id IS NULL OR m.status NOT IN ('sent', 'delivered', 'read') THEN 'no_evidence'
           ELSE 'confirmed_sent'
         END AS classification,
         EXISTS (SELECT 1 FROM public.order_logistics l JOIN public.order_documents v ON v.id = l.voucher_document_id AND v.status = 'validated'
                  WHERE l.order_id = d.order_id AND l.account_id = d.account_id AND l.voucher_document_id = d.voucher_document_id) AS current_voucher
    FROM d LEFT JOIN a ON a.did = d.id LEFT JOIN public.messages m ON m.id = a.mid AND a.n = 1
)
SELECT kind, status AS previous_status, classification, message_status, current_voucher,
       count(*) AS dispatches, count(DISTINCT order_id) AS orders
  FROM k GROUP BY 1, 2, 3, 4, 5 ORDER BY 1, 2, 3, 4;
