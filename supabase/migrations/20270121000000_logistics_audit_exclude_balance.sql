-- Preserve financial records, exclude AUD-14 from logistics audit views and historical classification.
-- This does NOT correct payments or mark cases solved. No data backfill.
CREATE OR REPLACE FUNCTION public.logistics_history_findings(p_account UUID, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (
  type_code TEXT, subject_kind TEXT, subject_id UUID, cause_key TEXT, fingerprint TEXT, order_id UUID, subject_at TIMESTAMPTZ,
  classification TEXT, reason_code TEXT, incorporable BOOLEAN, problem_at TIMESTAMPTZ, problem_at_source TEXT, evidence JSONB
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
-- findings:begin
WITH cancelled AS (
  SELECT c.order_id FROM public.order_cancellations c WHERE c.account_id = p_account
),
delivered AS (
  SELECT s.order_id, s.status_changed_at AS at, 'shalom_delivered'::text AS source
    FROM public.order_shipments s WHERE s.account_id = p_account AND s.logistic_status = 'delivered'
  UNION ALL
  SELECT m.order_id, m.delivered_at, 'manual_delivery'
    FROM public.order_manual_deliveries m WHERE m.account_id = p_account
),
-- the approved engine rules, with the SAME definitions the live detector uses
engine AS (
  SELECT r.code AS type_code, k.subject_kind, k.subject_id, k.cause_key, k.fingerprint, k.subject_at, k.evidence
    FROM unnest(ARRAY['AUD-01', 'AUD-03', 'AUD-07', 'AUD-08']) AS r(code)
    CROSS JOIN LATERAL public.logistics_detection_candidates(p_account, r.code) k
   -- a switched-off source says nothing
   WHERE (r.code <> 'AUD-08' OR EXISTS (SELECT 1 FROM public.order_shipment_settings x WHERE x.account_id = p_account AND x.shalom_tracking_enabled))
),
engine_findings AS (
  SELECT e.type_code, e.subject_kind, e.subject_id, e.cause_key, e.fingerprint,
         CASE WHEN e.subject_kind = 'order' THEN e.subject_id
              ELSE (SELECT d.order_id FROM public.order_documents d WHERE d.id = e.subject_id AND d.account_id = p_account) END AS order_id,
         e.subject_at,
         'confirmed_pending'::text AS classification,
         CASE e.type_code
           WHEN 'AUD-01' THEN 'voucher_without_order'
           WHEN 'AUD-03' THEN 'voucher_ocr_failed'
           WHEN 'AUD-07' THEN 'customer_message_failed'
           WHEN 'AUD-08' THEN 'guide_not_found_in_shalom'
           ELSE 'delivered_balance_not_recorded' END AS reason_code,
         TRUE AS incorporable,
         CASE e.type_code
           WHEN 'AUD-01' THEN e.subject_at
           WHEN 'AUD-03' THEN (SELECT d.updated_at FROM public.order_documents d WHERE d.id = e.subject_id AND d.account_id = p_account)
           WHEN 'AUD-07' THEN COALESCE(
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_template_dispatches t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)),
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_customer_template_dispatches t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)),
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_shipment_voucher_messages t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)),
             (SELECT COALESCE(t.finished_at, t.created_at) FROM public.order_shipment_messages t
               WHERE t.account_id = p_account AND t.id::text = split_part(e.fingerprint, ':', 1)))
           WHEN 'AUD-08' THEN (SELECT s.first_failure_at FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = e.subject_id LIMIT 1)
           ELSE (SELECT min(d.at) FROM delivered d WHERE d.order_id = e.subject_id) END AS problem_at,
         CASE e.type_code
           WHEN 'AUD-01' THEN 'voucher_uploaded'
           WHEN 'AUD-03' THEN 'last_ocr_attempt'
           WHEN 'AUD-07' THEN 'failed_send'
           WHEN 'AUD-08' THEN 'first_failed_query'
           ELSE 'delivery' END AS problem_at_source,
         e.evidence
    FROM engine e
),
-- AUD-10, the approved no-pickup rule (16 days), with its own evaluator
no_pickup AS (
  SELECT 'AUD-10'::text, 'order'::text, n.order_id, 'shalom_guide:' || n.guide_hash, n.guide_hash, n.order_id, n.entered_at,
         CASE n.outcome WHEN 'eligible' THEN 'confirmed_pending' WHEN 'no_reliable_date' THEN 'insufficient' ELSE 'investigate' END,
         'no_pickup_' || n.outcome,
         n.outcome <> 'no_reliable_date',
         CASE WHEN n.due_date IS NOT NULL THEN n.due_date::timestamp AT TIME ZONE 'America/Lima' END,
         CASE WHEN n.due_date IS NOT NULL THEN 'pickup_due_date' END,
         jsonb_build_array(jsonb_build_object('kind', 'note', 'note',
           'guide=' || n.guide_masked || ' arrival=' || COALESCE(n.arrival_date::text, 'unknown') || ' outcome=' || n.outcome))
    FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) n
   WHERE n.outcome IN ('eligible', 'awaiting_confirmation', 'delivery_ambiguous', 'tracking_attention', 'no_reliable_date', 'guide_change_ambiguous')
     -- doubtful states only matter once the term has passed
     AND (n.due_date IS NULL OR n.due_date <= (p_now AT TIME ZONE 'America/Lima')::date)
     AND EXISTS (SELECT 1 FROM public.order_shipments s
                  WHERE s.account_id = p_account AND s.order_id = n.order_id AND s.logistic_status = 'at_destination')
),
-- delivered with a balance, but from before the date the account trusts its balances
untrusted_balance AS (
  SELECT 'AUD-14'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'insufficient'::text,
         'balance_not_trusted_for_that_date'::text, FALSE,
         (SELECT min(d.at) FROM delivered d WHERE d.order_id = o.id), 'delivery'::text, '[]'::jsonb
    FROM public.order_confirmations o
    LEFT JOIN public.order_payment_settings ps ON ps.account_id = p_account AND ps.order_payments_enabled
    LEFT JOIN public.order_financials f ON f.order_id = o.id AND f.account_id = p_account
   WHERE o.account_id = p_account AND EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = o.id)
     AND (ps.balance_trusted_since IS NULL OR o.confirmed_at < ps.balance_trusted_since)
     AND COALESCE(f.financial_status, 'unpaid') IN ('unpaid', 'partially_paid')
     AND o.id NOT IN (SELECT order_id FROM cancelled)
),
-- ---------------- indicators: criteria NOT approved, report only ----------------
voucher_without_shipment AS (
  SELECT 'NEW-01'::text, 'order'::text, l.order_id, ''::text, ''::text, l.order_id, o.confirmed_at, 'investigate'::text,
         'validated_voucher_without_tracking'::text, FALSE, l.validated_at, 'voucher_validated'::text, '[]'::jsonb
    FROM public.order_logistics l
    JOIN public.order_confirmations o ON o.id = l.order_id AND o.account_id = p_account
   WHERE l.account_id = p_account AND l.voucher_document_id IS NOT NULL AND l.validated_at < p_now - interval '24 hours'
     AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = l.order_id)
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_carrier_documents m WHERE m.account_id = p_account AND m.order_id = l.order_id)
     AND NOT EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = l.order_id)
     AND l.order_id NOT IN (SELECT order_id FROM cancelled)
),
no_progress AS (
  SELECT 'AUD-05'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'insufficient'::text,
         'no_logistics_record_after_7_days'::text, FALSE, o.confirmed_at, 'order_confirmed'::text, '[]'::jsonb
    FROM public.order_confirmations o
   WHERE o.account_id = p_account AND o.confirmed_at < p_now - interval '7 days'
     AND NOT EXISTS (SELECT 1 FROM public.order_logistics l WHERE l.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.account_id = p_account AND d.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id = p_account AND s.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_payments p WHERE p.account_id = p_account AND p.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM public.order_manual_carrier_documents m WHERE m.account_id = p_account AND m.order_id = o.id)
     AND NOT EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = o.id)
     AND o.id NOT IN (SELECT order_id FROM cancelled)
),
not_packed AS (
  SELECT 'AUD-06'::text, 'order'::text, l.order_id, ''::text, ''::text, l.order_id, o.confirmed_at, 'investigate'::text,
         'validated_voucher_not_packed_after_48_hours'::text, FALSE, l.validated_at, 'voucher_validated'::text, '[]'::jsonb
    FROM public.order_logistics l
    JOIN public.order_confirmations o ON o.id = l.order_id AND o.account_id = p_account
   WHERE l.account_id = p_account AND l.status = 'voucher_validated' AND l.packaging_mode IS DISTINCT FROM 'voucher_direct'
     AND l.validated_at < p_now - interval '48 hours'
     AND NOT EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = l.order_id)
     AND l.order_id NOT IN (SELECT order_id FROM cancelled)
),
stale_tracking AS (
  SELECT 'AUD-09'::text, 'order'::text, s.order_id, ''::text, ''::text, s.order_id, o.confirmed_at, 'investigate'::text,
         'tracking_without_good_answer_for_72_hours'::text, FALSE, COALESCE(s.last_success_at, s.created_at), 'last_good_answer'::text, '[]'::jsonb
    FROM public.order_shipments s
    JOIN public.order_confirmations o ON o.id = s.order_id AND o.account_id = p_account
   WHERE s.account_id = p_account AND s.tracking_state = 'active' AND s.suspended_at IS NULL AND s.logistic_status IS DISTINCT FROM 'delivered'
     AND COALESCE(s.last_success_at, s.created_at) < p_now - interval '72 hours'
     AND s.order_id NOT IN (SELECT order_id FROM cancelled)
),
live_guides AS (
  SELECT s.order_id, s.tracking_number, s.tracking_code, s.created_at
    FROM public.order_shipments s
   WHERE s.account_id = p_account AND s.tracking_state <> 'stopped' AND s.tracking_number IS NOT NULL AND s.order_id NOT IN (SELECT order_id FROM cancelled)
),
shared_guide AS (
  SELECT 'AUD-13'::text, 'order'::text, g.order_id, ''::text, ''::text, g.order_id, o.confirmed_at, 'investigate'::text,
         'same_guide_on_several_orders'::text, FALSE, g.created_at, 'guide_registered'::text, '[]'::jsonb
    FROM live_guides g
    JOIN (SELECT tracking_number, tracking_code FROM live_guides GROUP BY 1, 2 HAVING count(DISTINCT order_id) > 1) dup
      ON dup.tracking_number = g.tracking_number AND dup.tracking_code IS NOT DISTINCT FROM g.tracking_code
    JOIN public.order_confirmations o ON o.id = g.order_id AND o.account_id = p_account
),
confirmed_sums AS (
  SELECT p.order_id, sum(p.amount) AS amount FROM public.order_payments p WHERE p.account_id = p_account AND p.status = 'confirmed' GROUP BY 1
),
balance_mismatch AS (
  SELECT 'NEW-02'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'investigate'::text,
         'recorded_balance_differs_from_confirmed_payments'::text, FALSE, f.updated_at, 'balance_updated'::text, '[]'::jsonb
    FROM public.order_confirmations o
    LEFT JOIN public.order_financials f ON f.order_id = o.id AND f.account_id = p_account
    LEFT JOIN confirmed_sums c ON c.order_id = o.id
   WHERE o.account_id = p_account AND COALESCE(f.paid_confirmed, 0) <> COALESCE(c.amount, 0)
),
refund_open AS (
  SELECT 'NEW-03'::text, 'order'::text, c.order_id, ''::text, ''::text, c.order_id, o.confirmed_at, 'investigate'::text,
         'cancelled_with_refund_not_recorded'::text, FALSE, c.cancelled_at, 'cancellation'::text, '[]'::jsonb
    FROM public.order_cancellations c
    JOIN public.order_confirmations o ON o.id = c.order_id AND o.account_id = p_account
   WHERE c.account_id = p_account AND c.refund_required
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refunds r
                      WHERE r.account_id = p_account AND r.order_id = c.order_id
                        AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refund_voids v WHERE v.refund_id = r.id))
),
cancelled_delivered AS (
  SELECT 'NEW-04'::text, 'order'::text, o.id, ''::text, ''::text, o.id, o.confirmed_at, 'investigate'::text,
         'cancelled_and_delivered'::text, FALSE, (SELECT min(d.at) FROM delivered d WHERE d.order_id = o.id), 'delivery'::text, '[]'::jsonb
    FROM public.order_confirmations o
   WHERE o.account_id = p_account AND o.id IN (SELECT order_id FROM cancelled) AND EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = o.id)
),
-- ---------------- solved: it failed once and there is evidence it was corrected ----------------
message_recovered AS (
  SELECT 'AUD-07'::text, 'order'::text, e.order_id, 'solved:destination_message'::text, ''::text, e.order_id, o.confirmed_at, 'resolved'::text,
         'failed_message_sent_later'::text, FALSE, min(e.created_at), 'first_failed_send'::text, '[]'::jsonb
    FROM public.order_shipment_events e
    JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
   WHERE e.account_id = p_account AND e.event_type = 'destination_customer_message_failed'
     AND EXISTS (SELECT 1 FROM public.order_shipment_events s
                  WHERE s.account_id = p_account AND s.order_id = e.order_id AND s.event_type = 'destination_customer_message_sent' AND s.created_at > e.created_at)
     AND NOT EXISTS (SELECT 1 FROM engine x WHERE x.type_code = 'AUD-07' AND x.subject_id = e.order_id)
   GROUP BY e.order_id, o.confirmed_at
),
-- the notice never arrived, but the order was delivered afterwards: there is nothing left to do
message_moot AS (
  SELECT 'AUD-07'::text, 'order'::text, e.order_id, 'solved:delivered_anyway'::text, ''::text, e.order_id, o.confirmed_at, 'resolved'::text,
         'failed_message_but_delivered'::text, FALSE, min(e.created_at), 'first_failed_send'::text, '[]'::jsonb
    FROM public.order_shipment_events e
    JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
   WHERE e.account_id = p_account AND e.event_type = 'destination_customer_message_failed'
     AND EXISTS (SELECT 1 FROM delivered d WHERE d.order_id = e.order_id)
     AND NOT EXISTS (SELECT 1 FROM public.order_shipment_events s
                      WHERE s.account_id = p_account AND s.order_id = e.order_id AND s.event_type = 'destination_customer_message_sent' AND s.created_at > e.created_at)
     AND NOT EXISTS (SELECT 1 FROM engine x WHERE x.type_code = 'AUD-07' AND x.subject_id = e.order_id)
   GROUP BY e.order_id, o.confirmed_at
),
guide_recovered AS (
  SELECT 'AUD-08'::text, 'order'::text, e.order_id, 'solved:tracking'::text, ''::text, e.order_id, o.confirmed_at, 'resolved'::text,
         'tracking_answered_later'::text, FALSE, min(e.created_at), 'first_attention'::text, '[]'::jsonb
    FROM public.order_shipment_events e
    JOIN public.order_confirmations o ON o.id = e.order_id AND o.account_id = p_account
    JOIN public.order_shipments s ON s.order_id = e.order_id AND s.account_id = p_account
   WHERE e.account_id = p_account AND e.event_type = 'requires_attention'
     AND s.last_error_kind IS NULL AND s.last_success_at > e.created_at AND s.tracking_state IN ('active', 'delivered')
   GROUP BY e.order_id, o.confirmed_at
)
SELECT * FROM engine_findings
UNION ALL SELECT * FROM no_pickup
UNION ALL SELECT * FROM voucher_without_shipment
UNION ALL SELECT * FROM no_progress
UNION ALL SELECT * FROM not_packed
UNION ALL SELECT * FROM stale_tracking
UNION ALL SELECT * FROM shared_guide
UNION ALL SELECT * FROM balance_mismatch
UNION ALL SELECT * FROM refund_open
UNION ALL SELECT * FROM cancelled_delivered
UNION ALL SELECT * FROM message_recovered
UNION ALL SELECT * FROM message_moot
UNION ALL SELECT * FROM guide_recovered
-- findings:end
$$;

CREATE OR REPLACE VIEW public.logistics_incident_board
WITH (security_invoker = true) AS
SELECT i.id, i.account_id, i.type_code, i.subject_kind, i.subject_id, i.cause_key, i.order_id, i.document_id, i.cause, i.priority, i.status,
       i.assignee_user_id, i.assignee_name, i.detected_at, i.updated_at, i.row_version, i.reopen_count,
       CASE WHEN h.origin = 'historical' THEN 'historical' ELSE 'new' END AS origin,
       COALESCE(h.problem_at, i.detected_at) AS problem_at,
       h.problem_at IS NOT NULL AS problem_at_known,
       CASE
         WHEN i.status = 'resolved' AND x.incident_id IS NOT NULL THEN 'dismissed'
         WHEN i.status = 'resolved' THEN 'resolved'
         WHEN i.status = 'in_progress' THEN 'in_progress'
         WHEN i.reopen_count > 0 THEN 'reopened'
         WHEN h.classification = 'investigate' THEN 'investigating'
         ELSE 'pending' END AS work_state,
       -- FALSE: the data no longer shows the problem. Nobody is assumed to have solved it: a person verifies and closes.
       d.present AS condition_present
  FROM public.logistics_incidents i
  LEFT JOIN public.logistics_history_incidents h ON h.incident_id = i.id
  LEFT JOIN public.logistics_incident_dispositions x ON x.incident_id = i.id AND x.version = i.row_version
  LEFT JOIN public.logistics_incident_detections d
    ON d.account_id = i.account_id AND d.type_code = i.type_code AND d.subject_kind = i.subject_kind AND d.subject_id = i.subject_id
   AND d.cause_key = i.cause_key AND d.incident_id = i.id
 WHERE i.type_code <> 'AUD-14';

REVOKE ALL ON public.logistics_incident_board FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.logistics_incident_board TO authenticated, service_role;

-- Keyler-only operational policy: the live detector must not recreate financial AUD-14 cases.
-- Preserve the historical incident rows and keep every other rule and account unchanged.
UPDATE public.logistics_incident_rules
   SET enabled = FALSE
 WHERE account_id = '4d04a2e0-62b8-4508-a046-4b125aa2e8db'::uuid
   AND type_code = 'AUD-14'
   AND enabled = TRUE;
