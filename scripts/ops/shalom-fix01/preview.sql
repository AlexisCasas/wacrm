-- SHALOM-FIX-01 · READ-ONLY preview of the reconciliation (usable BEFORE the migration exists). Same rules as reconcile_order_customer_templates
-- (CI checks both give the same counts). No customer data is printed.
-- psql -v account=<uuid> -v since=<timestamptz> -v until=<timestamptz>   (run with default_transaction_read_only=on)
    WITH pending AS (
      SELECT x.* FROM public.order_customer_template_dispatches x
       WHERE x.account_id = :'account' AND x.status IN ('claimed', 'sending', 'uncertain')
    ), c AS (
      SELECT p.id AS did, m.id AS mid
        FROM pending p JOIN public.messages m
          ON m.conversation_id = p.conversation_id AND m.template_name = p.template_name AND m.content_type = 'template'
         AND m.sender_type = 'agent' AND m.sender_id = p.actor_user_id
         AND m.created_at >= p.sending_at - interval '5 seconds' AND m.created_at < p.sending_at + interval '2 minutes'
       WHERE NOT EXISTS (SELECT 1 FROM public.order_customer_template_dispatches o WHERE o.message_row_id = m.id)
    ), shared AS (
      SELECT c.mid FROM c GROUP BY c.mid HAVING count(*) > 1
    ), a AS (
      SELECT c.did, count(*) AS n, min(c.mid::text)::uuid AS mid, bool_or(c.mid IN (SELECT s.mid FROM shared s)) AS is_shared
        FROM c GROUP BY c.did
    ), d AS (
      SELECT p.* FROM pending p
       WHERE COALESCE(p.sending_at, p.claimed_at) >= :'since'::timestamptz AND COALESCE(p.sending_at, p.claimed_at) < :'until'::timestamptz
    )
    , k AS (
    SELECT d.id, d.order_id, d.kind, d.status,
           EXISTS (SELECT 1 FROM public.order_logistics l JOIN public.order_documents cv ON cv.id = l.voucher_document_id AND cv.status = 'validated'
                    WHERE l.order_id = d.order_id AND l.account_id = d.account_id AND l.voucher_document_id = d.voucher_document_id) AS current_voucher,
           CASE
             WHEN d.status <> 'uncertain' AND COALESCE(d.sending_at, d.claimed_at) > now() - interval '10 minutes' THEN 'in_flight'
             WHEN EXISTS (SELECT 1 FROM public.order_tracking_modes t WHERE t.account_id = d.account_id AND t.order_id = d.order_id AND t.tracking_mode <> 'shalom') THEN 'other_agency'
             WHEN EXISTS (SELECT 1 FROM public.order_cancellations k WHERE k.account_id = d.account_id AND k.order_id = d.order_id) THEN 'cancelled_order'
             WHEN d.sending_at IS NULL THEN 'never_sent'
             WHEN a.n IS NULL THEN 'no_evidence'
             WHEN a.n > 1 OR a.is_shared THEN 'ambiguous'
             WHEN m.status = 'failed' THEN 'delivery_failed'
             WHEN m.message_id IS NULL OR m.status NOT IN ('sent', 'delivered', 'read') THEN 'no_evidence'
             WHEN NOT COALESCE(CASE d.kind
                    WHEN 'summary' THEN
                          strpos(m.content_text, NULLIF(btrim(v.reviewed_data->>'shalom_number'), '')) > 0
                      AND strpos(m.content_text, NULLIF(btrim(v.reviewed_data->>'shalom_code'), '')) > 0
                    ELSE
                          EXISTS (SELECT 1 FROM (SELECT o.customer_name AS val
                                                 UNION ALL SELECT e.changes->'customer_name'->>'old' FROM public.order_edits e
                                                  WHERE e.account_id = d.account_id AND e.order_id = d.order_id AND e.created_at > d.sending_at) n
                                   WHERE strpos(regexp_replace(m.content_text, '\s+', ' ', 'g'), NULLIF(btrim(regexp_replace(n.val, '\s+', ' ', 'g')), '')) > 0)
                      AND EXISTS (SELECT 1 FROM (SELECT NULLIF(btrim(v.reviewed_data->>'destination'), '') AS val
                                                 UNION ALL SELECT o.destination WHERE NULLIF(btrim(v.reviewed_data->>'destination'), '') IS NULL
                                                 UNION ALL SELECT e.changes->'destination'->>'old' FROM public.order_edits e
                                                  WHERE e.account_id = d.account_id AND e.order_id = d.order_id AND e.created_at > d.sending_at
                                                    AND NULLIF(btrim(v.reviewed_data->>'destination'), '') IS NULL) t
                                   WHERE strpos(regexp_replace(m.content_text, '\s+', ' ', 'g'), NULLIF(btrim(regexp_replace(t.val, '\s+', ' ', 'g')), '')) > 0)
                  END, FALSE) THEN 'content_mismatch'
             ELSE 'confirmed_sent'
           END AS class
      FROM d
      LEFT JOIN a ON a.did = d.id
      LEFT JOIN public.messages m ON m.id = a.mid AND a.n = 1
      LEFT JOIN public.order_documents v ON v.id = d.voucher_document_id AND v.account_id = d.account_id
      LEFT JOIN public.order_confirmations o ON o.id = d.order_id AND o.account_id = d.account_id
    ), x AS (
      SELECT k.*, CASE WHEN class = 'confirmed_sent' THEN '1_confirmado'
                       WHEN class IN ('ambiguous', 'no_evidence', 'content_mismatch') THEN '2_incierto_revisar'
                       WHEN class = 'in_flight' THEN '3_en_curso_reintentar'
                       ELSE '4_no_recuperable' END AS category
        FROM k
    ), per_order AS (
      SELECT order_id,
             bool_and(category = '1_confirmado') AS all_confirmed,
             bool_or(category = '1_confirmado') AS any_confirmed,
             bool_or(kind = 'voucher' AND category = '1_confirmado' AND current_voucher) AS becomes_processed
        FROM x GROUP BY order_id
    )
    SELECT 'envios' AS section, category, class AS classification, kind, status AS previous_status, count(*) AS sends, count(DISTINCT order_id) AS orders
      FROM x GROUP BY category, class, kind, status
    UNION ALL
    SELECT 'total', category, NULL, NULL, NULL, count(*), count(DISTINCT order_id) FROM x GROUP BY category
    UNION ALL
    SELECT 'total', '0_todos', NULL, NULL, NULL, count(*), count(DISTINCT order_id) FROM x
    UNION ALL
    SELECT 'pedidos', CASE WHEN all_confirmed THEN 'todo_confirmado' WHEN any_confirmed THEN 'parcial' ELSE 'nada_confirmado' END, NULL, NULL, NULL, NULL, count(*)
      FROM per_order GROUP BY 2
    UNION ALL
    SELECT 'pedidos', 'pasan_a_procesado', NULL, NULL, NULL, NULL, count(*) FROM per_order WHERE becomes_processed
    ORDER BY 1, 2, 3, 4, 5;
