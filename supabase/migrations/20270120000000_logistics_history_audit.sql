-- ============================================================
-- 20270120000000_logistics_history_audit
--
-- Fase 3 · historical audit and continuous follow-up of UNSOLVED logistics problems.
--
--   1. logistics_history_findings(account)        read-only classification of every confirmed order, from the first one.
--   2. incorporate_logistics_history(...)         writes incidents ONLY for an explicit, hash-bound list approved by a supervisor.
--   3. run_logistics_history_followup(account)    new problems of orders older than detect_from. OFF by default, nothing schedules it.
--   4. dismiss_logistics_incident(...)            "Descartado": a resolution a supervisor marks as not being a real incident.
--   5. logistics_incident_board / _overview       what the existing screen reads: origin, problem date, working state and real counts.
--
-- Additive only: new tables, functions and one view. No existing table, column, function, trigger, policy or switch is altered.
-- detect_from is never changed. Nothing here writes to an order, payment, voucher, shipment, conversation or message.
-- Applying it switches nothing on.
-- ============================================================

-- ---------------- tables ----------------
CREATE TABLE IF NOT EXISTS public.logistics_history_batches (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  -- the exact list that was authorized: re-running the same list resumes the same batch
  manifest_sha256 TEXT NOT NULL CHECK (manifest_sha256 ~ '^[0-9a-f]{64}$'),
  item_count INTEGER NOT NULL CHECK (item_count BETWEEN 1 AND 2000),
  authorization_note TEXT NOT NULL CHECK (char_length(btrim(authorization_note)) BETWEEN 1 AND 500),
  authorized_by UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (account_id, manifest_sha256)
);

-- Which incidents come from this file, and when the problem started. An incident without a row here was detected live.
CREATE TABLE IF NOT EXISTS public.logistics_history_incidents (
  incident_id UUID PRIMARY KEY,
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  batch_id UUID REFERENCES public.logistics_history_batches(id) ON DELETE CASCADE,
  origin TEXT NOT NULL CHECK (origin IN ('historical', 'follow_up')),
  classification TEXT NOT NULL CHECK (classification IN ('confirmed_pending', 'investigate')),
  reason_code TEXT NOT NULL,
  -- NULL when no source records when it started: never invented
  problem_at TIMESTAMPTZ,
  problem_at_source TEXT,
  incorporated_at TIMESTAMPTZ NOT NULL,
  FOREIGN KEY (incident_id, account_id) REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS logistics_history_incidents_account_idx ON public.logistics_history_incidents (account_id, origin);

CREATE TABLE IF NOT EXISTS public.logistics_incident_dispositions (
  incident_id UUID NOT NULL,
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  -- row_version of the dismissal: a later reopening makes this row stop applying, without erasing it
  version INTEGER NOT NULL,
  reason TEXT NOT NULL,
  actor_user_id UUID NOT NULL,
  request_key TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (incident_id, version),
  FOREIGN KEY (incident_id, account_id) REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE
);

CREATE TABLE IF NOT EXISTS public.logistics_history_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  follow_up_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  -- only problems that started on or after this instant are followed up; older ones need an authorized batch
  follow_up_since TIMESTAMPTZ,
  per_run_limit INTEGER NOT NULL DEFAULT 25 CHECK (per_run_limit BETWEEN 1 AND 200),
  min_interval_minutes INTEGER NOT NULL DEFAULT 60 CHECK (min_interval_minutes BETWEEN 5 AND 1440),
  last_run_at TIMESTAMPTZ,
  last_result JSONB,
  consecutive_failures INTEGER NOT NULL DEFAULT 0,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT logistics_history_settings_since CHECK (NOT follow_up_enabled OR follow_up_since IS NOT NULL)
);

ALTER TABLE public.logistics_history_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_history_incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incident_dispositions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_history_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.logistics_history_batches, public.logistics_history_incidents, public.logistics_incident_dispositions,
  public.logistics_history_settings FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.logistics_history_batches, public.logistics_history_incidents, public.logistics_incident_dispositions,
  public.logistics_history_settings TO authenticated, service_role;
-- switching the follow-up on or off is an operator action
GRANT INSERT, UPDATE ON public.logistics_history_settings TO service_role;

DROP POLICY IF EXISTS logistics_history_batches_select ON public.logistics_history_batches;
CREATE POLICY logistics_history_batches_select ON public.logistics_history_batches FOR SELECT USING (public.logistics_incidents_access(account_id));
DROP POLICY IF EXISTS logistics_history_incidents_select ON public.logistics_history_incidents;
CREATE POLICY logistics_history_incidents_select ON public.logistics_history_incidents FOR SELECT USING (public.logistics_incidents_access(account_id));
DROP POLICY IF EXISTS logistics_incident_dispositions_select ON public.logistics_incident_dispositions;
CREATE POLICY logistics_incident_dispositions_select ON public.logistics_incident_dispositions FOR SELECT USING (public.logistics_incidents_access(account_id));
DROP POLICY IF EXISTS logistics_history_settings_select ON public.logistics_history_settings;
CREATE POLICY logistics_history_settings_select ON public.logistics_history_settings FOR SELECT USING (public.logistics_incidents_access(account_id));

-- ---------------------------------------------------------------
-- 1. Findings. STABLE: PostgreSQL refuses any write in here.
--   confirmed_pending  an APPROVED rule says the problem holds now
--   investigate        an anomaly a person has to judge
--   insufficient       the data cannot establish whether there is a problem
--   resolved           there is evidence it happened and was corrected
-- incorporable = TRUE only for approved rules (AUD-01, 03, 07, 08, 10, 14). NEW-xx and AUD-05/06/09/13 are indicators for the report:
-- their criteria are not approved and nothing can register them.
-- The text between the markers is also run, unchanged, as a read-only simulation before this migration exists (scripts/f3-history).
-- ---------------------------------------------------------------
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
    FROM unnest(ARRAY['AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14']) AS r(code)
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
UNION ALL SELECT * FROM untrusted_balance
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
ALTER FUNCTION public.logistics_history_findings(UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_history_findings(UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.logistics_history_findings(UUID, TIMESTAMPTZ) TO service_role;

-- Is there already an incident (open OR solved) for this cause? AUD-10 keeps one open case per order whatever the guide.
CREATE OR REPLACE FUNCTION public.logistics_history_registered(p_account UUID, p_type TEXT, p_kind TEXT, p_subject UUID, p_cause TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (SELECT 1 FROM public.logistics_incidents i
                  WHERE i.account_id = p_account AND i.type_code = p_type AND i.subject_kind = p_kind AND i.subject_id = p_subject
                    AND (i.cause_key = p_cause OR (p_type = 'AUD-10' AND i.status <> 'resolved')))
$$;
ALTER FUNCTION public.logistics_history_registered(UUID, TEXT, TEXT, UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_history_registered(UUID, TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- Writes ONE incident from a finding. Internal: callers hold the locks and have checked it is not registered.
CREATE OR REPLACE FUNCTION public.logistics_history_register(
  p_account UUID, p_batch UUID, p_origin TEXT, p_finding JSONB, p_actor UUID, p_actor_name TEXT, p_actor_role TEXT, p_now TIMESTAMPTZ
) RETURNS UUID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_system CONSTANT UUID := '00000000-0000-0000-0000-000000000000';
  v_type public.logistics_incident_types%ROWTYPE;
  v_code TEXT := p_finding ->> 'type_code';
  v_kind TEXT := p_finding ->> 'subject_kind';
  v_subject UUID := (p_finding ->> 'subject_id')::uuid;
  v_cause TEXT := p_finding ->> 'cause_key';
  v_incident public.logistics_incidents%ROWTYPE;
  v_event UUID;
BEGIN
  SELECT * INTO v_type FROM public.logistics_incident_types t WHERE t.code = v_code;
  INSERT INTO public.logistics_incidents
    (account_id, type_code, subject_kind, subject_id, cause_key, order_id, document_id, priority, area, cause, detected_at, created_by, updated_at)
  VALUES
    (p_account, v_code, v_kind, v_subject, v_cause,
     CASE WHEN v_kind = 'order' THEN v_subject ELSE (p_finding ->> 'order_id')::uuid END,
     CASE WHEN v_kind = 'document' THEN v_subject END,
     v_type.default_priority, v_type.default_area,
     CASE p_finding ->> 'reason_code'
       WHEN 'voucher_without_order' THEN 'Comprobante sin pedido asociado.'
       WHEN 'voucher_ocr_failed' THEN 'La lectura del comprobante falló y nadie lo ha revisado.'
       WHEN 'customer_message_failed' THEN 'El último envío de un mensaje al cliente falló.'
       WHEN 'guide_not_found_in_shalom' THEN 'Shalom no encuentra la guía registrada.'
       WHEN 'delivered_balance_not_recorded' THEN 'Entregado, pero los pagos confirmados en WACRM no cubren el total. Verificar si se cobró y falta registrarlo.'
       WHEN 'no_pickup_eligible' THEN 'En destino sin recoger desde hace 16 días o más.'
       ELSE 'En destino fuera de plazo: Shalom no permite confirmar si fue recogido.' END,
     p_now, v_system, p_now)
  RETURNING * INTO v_incident;

  INSERT INTO public.logistics_incident_events
    (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, detail)
  VALUES
    (p_account, v_incident.id, 1, 'created', NULL, 'detected', p_actor, p_actor_name, p_actor_role,
     jsonb_build_object('source', p_origin, 'batch_id', p_batch, 'classification', p_finding ->> 'classification',
                        'reason_code', p_finding ->> 'reason_code', 'problem_at', p_finding ->> 'problem_at'))
  RETURNING id INTO v_event;
  PERFORM public.logistics_incidents_add_evidence_rows(p_account, v_incident.id, v_event, p_actor, p_finding -> 'evidence');

  -- hand it to the live detectors, so they follow its clearing and reappearance like any other incident
  IF v_code IN ('AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14') THEN
    INSERT INTO public.logistics_incident_detections
      (account_id, type_code, subject_kind, subject_id, cause_key, fingerprint, present, first_seen_at, last_seen_at, incident_id)
    VALUES (p_account, v_code, v_kind, v_subject, v_cause, p_finding ->> 'fingerprint', TRUE, p_now, p_now, v_incident.id)
    ON CONFLICT (account_id, type_code, subject_kind, subject_id, cause_key) DO UPDATE
      SET incident_id = EXCLUDED.incident_id, fingerprint = EXCLUDED.fingerprint, present = TRUE, cleared_at = NULL, last_seen_at = EXCLUDED.last_seen_at;
  ELSIF v_code = 'AUD-10' THEN
    INSERT INTO public.shalom_no_pickup_detections AS d
      (account_id, order_id, guide_hash, guide_masked, identifier_version, arrival_id, arrival_date, due_date, offset_days, entered_source,
       date_basis, incident_id, detected_at)
    SELECT p_account, e.order_id, e.guide_hash, e.guide_masked, e.identifier_version, e.arrival_id, e.arrival_date, e.due_date, 16,
           e.entered_source, e.date_basis, v_incident.id, p_now
      FROM public.shalom_no_pickup_evaluate(p_account, 16, p_now) e
     WHERE e.order_id = v_subject AND e.guide_hash = p_finding ->> 'fingerprint' AND e.outcome = 'eligible'
    ON CONFLICT (account_id, order_id, guide_hash) DO UPDATE SET incident_id = COALESCE(d.incident_id, EXCLUDED.incident_id);
  END IF;

  INSERT INTO public.logistics_history_incidents
    (incident_id, account_id, batch_id, origin, classification, reason_code, problem_at, problem_at_source, incorporated_at)
  VALUES (v_incident.id, p_account, p_batch, p_origin, p_finding ->> 'classification', p_finding ->> 'reason_code',
          (p_finding ->> 'problem_at')::timestamptz, p_finding ->> 'problem_at_source', p_now);
  RETURN v_incident.id;
END; $$;
ALTER FUNCTION public.logistics_history_register(UUID, UUID, TEXT, JSONB, UUID, TEXT, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_history_register(UUID, UUID, TEXT, JSONB, UUID, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;

-- The locks the live detectors take, in a fixed order: nothing detects while this registers.
CREATE OR REPLACE FUNCTION public.logistics_history_lock(p_account UUID)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE t TEXT;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('logistics_history:' || p_account::text, 0));
  FOREACH t IN ARRAY ARRAY['AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14'] LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended('logistics_detect:' || p_account::text || ':' || t, 0));
  END LOOP;
  PERFORM pg_advisory_xact_lock(hashtextextended('shalom_no_pickup:' || p_account::text, 0));
END; $$;
ALTER FUNCTION public.logistics_history_lock(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_history_lock(UUID) FROM PUBLIC, anon, authenticated, service_role;

-- The fingerprint of an authorized list: order of the items does not matter.
CREATE OR REPLACE FUNCTION public.logistics_history_manifest_sha256(p_items JSONB)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
SET search_path = public
AS $$
  SELECT encode(sha256(convert_to(COALESCE(string_agg(k, E'\n' ORDER BY k COLLATE "C"), ''), 'UTF8')), 'hex')
    FROM (SELECT concat_ws('|', x ->> 'type_code', x ->> 'subject_kind', x ->> 'subject_id', COALESCE(x ->> 'cause_key', '')) AS k
            FROM jsonb_array_elements(p_items) x) q
$$;
ALTER FUNCTION public.logistics_history_manifest_sha256(JSONB) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_history_manifest_sha256(JSONB) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.logistics_history_manifest_sha256(JSONB) TO service_role;

-- ---------------------------------------------------------------
-- 2. Incorporation of an AUTHORIZED list. Idempotent and resumable: each call registers at most p_limit incidents; call again while has_more.
-- Every item is verified again against live data: one that was solved meanwhile is not registered.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.incorporate_logistics_history(
  p_account UUID, p_actor UUID, p_items JSONB, p_manifest_sha256 TEXT, p_note TEXT, p_limit INTEGER DEFAULT 50, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET lock_timeout = '5s'
SET statement_timeout = '30s'
AS $$
DECLARE
  a RECORD;
  v_batch UUID;
  v_count INTEGER;
  v_created INTEGER := 0;
  v_registered INTEGER := 0;
  v_stale INTEGER := 0;
  v_more BOOLEAN := FALSE;
  r RECORD;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  IF a.actor_role IS DISTINCT FROM 'supervisor' THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 OR p_now IS NULL OR NULLIF(btrim(p_note), '') IS NULL
     OR p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  v_count := jsonb_array_length(p_items);
  IF v_count < 1 OR v_count > 2000 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF p_manifest_sha256 IS DISTINCT FROM public.logistics_history_manifest_sha256(p_items) THEN
    RAISE EXCEPTION 'manifest_mismatch' USING ERRCODE = '22023';
  END IF;

  PERFORM public.logistics_history_lock(p_account);
  INSERT INTO public.logistics_history_batches (account_id, manifest_sha256, item_count, authorization_note, authorized_by)
  VALUES (p_account, p_manifest_sha256, v_count, btrim(p_note), p_actor)
  ON CONFLICT (account_id, manifest_sha256) DO NOTHING;
  SELECT id INTO v_batch FROM public.logistics_history_batches b WHERE b.account_id = p_account AND b.manifest_sha256 = p_manifest_sha256;

  FOR r IN
    WITH wanted AS (
      SELECT DISTINCT x ->> 'type_code' AS type_code, x ->> 'subject_kind' AS subject_kind, (x ->> 'subject_id')::uuid AS subject_id,
             COALESCE(x ->> 'cause_key', '') AS cause_key
        FROM jsonb_array_elements(p_items) x
    ), live AS MATERIALIZED (
      SELECT * FROM public.logistics_history_findings(p_account, p_now) f
       WHERE f.incorporable AND f.classification IN ('confirmed_pending', 'investigate')
    )
    SELECT w.*, to_jsonb(l) AS finding,
           public.logistics_history_registered(p_account, w.type_code, w.subject_kind, w.subject_id, w.cause_key) AS registered
      FROM wanted w
      LEFT JOIN live l ON l.type_code = w.type_code AND l.subject_kind = w.subject_kind AND l.subject_id = w.subject_id AND l.cause_key = w.cause_key
     ORDER BY w.type_code, w.subject_id, w.cause_key
  LOOP
    IF r.registered THEN
      v_registered := v_registered + 1;
    ELSIF r.finding IS NULL THEN
      v_stale := v_stale + 1;
    ELSIF v_created >= p_limit THEN
      v_more := TRUE;
    ELSE
      PERFORM public.logistics_incidents_cause_lock(p_account, r.type_code, r.subject_kind, r.subject_id, r.cause_key);
      -- checked again under the same lock a person takes when creating or reopening by hand
      IF public.logistics_history_registered(p_account, r.type_code, r.subject_kind, r.subject_id, r.cause_key) THEN
        v_registered := v_registered + 1;
      ELSE
        PERFORM public.logistics_history_register(p_account, v_batch, 'historical', r.finding, p_actor, a.actor_name, a.actor_role, p_now);
        v_created := v_created + 1;
      END IF;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('ok', TRUE, 'batch_id', v_batch, 'items', v_count, 'created', v_created,
                            'already_registered', v_registered, 'no_longer_pending', v_stale, 'has_more', v_more);
END; $$;
ALTER FUNCTION public.incorporate_logistics_history(UUID, UUID, JSONB, TEXT, TEXT, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.incorporate_logistics_history(UUID, UUID, JSONB, TEXT, TEXT, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.incorporate_logistics_history(UUID, UUID, JSONB, TEXT, TEXT, INTEGER, TIMESTAMPTZ) TO service_role;

-- ---------------------------------------------------------------
-- 3. Follow-up. The live detectors only open incidents for orders confirmed from detect_from on, so a NEW problem of an older order would
-- never appear. This covers exactly that: old order + problem that started after follow_up_since + approved and enabled rule.
-- One transaction per account; never waits; a failure is recorded and retried later.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.run_logistics_history_followup(p_account UUID, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET lock_timeout = '3s'
SET statement_timeout = '20s'
AS $$
DECLARE
  v_system CONSTANT UUID := '00000000-0000-0000-0000-000000000000';
  v_cfg public.logistics_history_settings%ROWTYPE;
  v_from TIMESTAMPTZ;
  v_created INTEGER := 0;
  v_more BOOLEAN := FALSE;
  v_error TEXT;
  v_result JSONB;
  r RECORD;
BEGIN
  IF p_account IS NULL OR p_now IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_request');
  END IF;
  SELECT * INTO v_cfg FROM public.logistics_history_settings s WHERE s.account_id = p_account;
  IF v_cfg.follow_up_enabled IS NOT TRUE THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  SELECT s.detect_from INTO v_from FROM public.logistics_incident_settings s
    JOIN public.order_integration_settings o ON o.account_id = s.account_id AND o.logistics_mvp_enabled
   WHERE s.account_id = p_account AND s.enabled;
  IF v_from IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF NOT pg_try_advisory_xact_lock(hashtextextended('logistics_history:' || p_account::text, 0)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_running');
  END IF;
  -- read again under the lock
  SELECT * INTO v_cfg FROM public.logistics_history_settings s WHERE s.account_id = p_account;
  IF v_cfg.last_run_at IS NOT NULL AND p_now < v_cfg.last_run_at
       + make_interval(mins => v_cfg.min_interval_minutes * (2 ^ LEAST(v_cfg.consecutive_failures, 5))::integer) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_due');
  END IF;

  BEGIN
    PERFORM public.logistics_history_lock(p_account);
    FOR r IN
      SELECT to_jsonb(f) AS finding, f.type_code, f.subject_kind, f.subject_id, f.cause_key
        FROM public.logistics_history_findings(p_account, p_now) f
       WHERE f.incorporable AND f.classification = 'confirmed_pending'
         AND f.subject_at < v_from                        -- newer ones belong to the live detectors
         AND f.problem_at >= v_cfg.follow_up_since        -- the older backlog needs an authorized batch
         AND (EXISTS (SELECT 1 FROM public.logistics_incident_rules x WHERE x.account_id = p_account AND x.type_code = f.type_code AND x.enabled)
              OR (f.type_code = 'AUD-10' AND EXISTS (SELECT 1 FROM public.shalom_no_pickup_settings n
                                                       WHERE n.account_id = p_account AND n.enabled AND n.open_incidents)))
         AND NOT public.logistics_history_registered(p_account, f.type_code, f.subject_kind, f.subject_id, f.cause_key)
       ORDER BY f.problem_at, f.subject_id, f.cause_key
       LIMIT v_cfg.per_run_limit + 1
    LOOP
      IF v_created >= v_cfg.per_run_limit THEN
        v_more := TRUE;
        EXIT;
      END IF;
      PERFORM public.logistics_incidents_cause_lock(p_account, r.type_code, r.subject_kind, r.subject_id, r.cause_key);
      IF NOT public.logistics_history_registered(p_account, r.type_code, r.subject_kind, r.subject_id, r.cause_key) THEN
        PERFORM public.logistics_history_register(p_account, NULL, 'follow_up', r.finding, v_system, 'system', 'system', p_now);
        v_created := v_created + 1;
      END IF;
    END LOOP;
  EXCEPTION WHEN query_canceled OR OTHERS THEN
    v_error := SQLSTATE;
    v_created := 0;
  END;

  v_result := CASE WHEN v_error IS NULL THEN jsonb_build_object('ok', TRUE, 'created', v_created, 'has_more', v_more)
                   ELSE jsonb_build_object('ok', FALSE, 'reason', 'failed', 'error', v_error) END;
  UPDATE public.logistics_history_settings
     SET last_run_at = p_now, last_result = v_result,
         consecutive_failures = CASE WHEN v_error IS NULL THEN 0 ELSE consecutive_failures + 1 END
   WHERE account_id = p_account;
  RETURN v_result;
END; $$;
ALTER FUNCTION public.run_logistics_history_followup(UUID, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_logistics_history_followup(UUID, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_logistics_history_followup(UUID, TIMESTAMPTZ) TO service_role;

-- ---------------------------------------------------------------
-- 4. Dismiss. No new incident status: it is assigned and resolved through the existing functions (so every existing rule and gate applies)
-- and marked as dismissed. Supervisors only.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.dismiss_logistics_incident(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_incident UUID, p_expected_version INTEGER, p_reason TEXT, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  i public.logistics_incidents%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_done public.logistics_incident_dispositions%ROWTYPE;
  v_step JSONB;
  v_version INTEGER := p_expected_version;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  IF a.actor_role IS DISTINCT FROM 'supervisor' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'supervisor_required');
  END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 480 OR p_request_key IS NULL OR char_length(p_request_key) > 90 THEN
    RAISE EXCEPTION 'reason_required' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = p_incident AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  SELECT * INTO v_done FROM public.logistics_incident_dispositions d WHERE d.incident_id = p_incident AND d.request_key = p_request_key;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
  END IF;
  IF p_expected_version IS DISTINCT FROM i.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', i.row_version);
  END IF;
  IF i.status = 'resolved' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_resolved', 'row_version', i.row_version);
  END IF;
  IF i.status = 'detected' THEN
    v_step := public.assign_logistics_incident(p_account => p_account, p_actor => p_actor, p_request_key => p_request_key || ':a',
                                               p_incident => p_incident, p_expected_version => v_version, p_assignee => p_actor);
    IF NOT (v_step ->> 'ok')::boolean THEN RETURN v_step; END IF;
    v_version := (v_step ->> 'row_version')::integer;
  END IF;
  v_step := public.resolve_logistics_incident(p_account, p_actor, p_request_key || ':r', p_incident, v_version, 'Descartado: ' || v_reason, NULL, p_now);
  IF NOT (v_step ->> 'ok')::boolean THEN
    -- do not leave it half done (assigned but not dismissed)
    RAISE EXCEPTION 'dismiss_failed' USING ERRCODE = 'P0001';
  END IF;
  INSERT INTO public.logistics_incident_dispositions (incident_id, account_id, version, reason, actor_user_id, request_key)
  VALUES (p_incident, p_account, (v_step ->> 'row_version')::integer, v_reason, p_actor, p_request_key);
  RETURN v_step;
END; $$;
ALTER FUNCTION public.dismiss_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.dismiss_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.dismiss_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, TIMESTAMPTZ) TO service_role;

-- ---------------------------------------------------------------
-- 5. What the screen reads. security_invoker: the caller's row-level security applies to every table underneath.
-- ---------------------------------------------------------------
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
   AND d.cause_key = i.cause_key AND d.incident_id = i.id;
REVOKE ALL ON public.logistics_incident_board FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.logistics_incident_board TO authenticated, service_role;

-- Real counts for the filters applied (not for the loaded page). Incidents and affected orders are different numbers.
CREATE OR REPLACE FUNCTION public.logistics_incident_overview(
  p_account UUID, p_state TEXT DEFAULT NULL, p_type TEXT DEFAULT NULL, p_priority TEXT DEFAULT NULL, p_assignee UUID DEFAULT NULL,
  p_unassigned BOOLEAN DEFAULT FALSE, p_origin TEXT DEFAULT NULL, p_detected_from TIMESTAMPTZ DEFAULT NULL, p_detected_to TIMESTAMPTZ DEFAULT NULL,
  p_problem_from TIMESTAMPTZ DEFAULT NULL, p_problem_to TIMESTAMPTZ DEFAULT NULL, p_ref_lo UUID DEFAULT NULL, p_ref_hi UUID DEFAULT NULL
) RETURNS JSONB
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public
AS $$
  SELECT jsonb_build_object(
           'incidents', count(*),
           'orders', count(DISTINCT b.order_id),
           'high', count(*) FILTER (WHERE b.priority = 'high'),
           'unassigned', count(*) FILTER (WHERE b.assignee_user_id IS NULL),
           'in_progress', count(*) FILTER (WHERE b.work_state = 'in_progress'),
           'historical', count(*) FILTER (WHERE b.origin = 'historical'))
    FROM public.logistics_incident_board b
   WHERE b.account_id = p_account
     AND (p_state IS NULL OR (p_state = 'open' AND b.status <> 'resolved') OR b.work_state = p_state)
     AND (p_type IS NULL OR b.type_code = p_type)
     AND (p_priority IS NULL OR b.priority = p_priority)
     AND (p_assignee IS NULL OR b.assignee_user_id = p_assignee)
     AND (NOT p_unassigned OR b.assignee_user_id IS NULL)
     AND (p_origin IS NULL OR b.origin = p_origin)
     AND (p_detected_from IS NULL OR b.detected_at >= p_detected_from)
     AND (p_detected_to IS NULL OR b.detected_at < p_detected_to)
     AND (p_problem_from IS NULL OR b.problem_at >= p_problem_from)
     AND (p_problem_to IS NULL OR b.problem_at < p_problem_to)
     AND (p_ref_lo IS NULL OR b.order_id BETWEEN p_ref_lo AND p_ref_hi OR b.document_id BETWEEN p_ref_lo AND p_ref_hi)
$$;
ALTER FUNCTION public.logistics_incident_overview(UUID, TEXT, TEXT, TEXT, UUID, BOOLEAN, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incident_overview(UUID, TEXT, TEXT, TEXT, UUID, BOOLEAN, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, UUID, UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.logistics_incident_overview(UUID, TEXT, TEXT, TEXT, UUID, BOOLEAN, TEXT, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, TIMESTAMPTZ, UUID, UUID) TO authenticated, service_role;
