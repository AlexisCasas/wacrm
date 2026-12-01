-- ============================================================
-- 20261211000000_shalom_no_pickup_detection
--
-- Fase 3 · F3-02A: detection of orders NOT PICKED UP at the Shalom destination (AUD-10). Additive: three new tables, new functions and one
-- new AFTER trigger on order_shipments that only INSERTS into a new table. No existing table, column, function, trigger, alert or message
-- is altered. The existing day-15 alert (evaluate_destination_alerts), the pickup condition (alerted_15d / abandoned) and the customer
-- message keep working exactly as before and are not duplicated: this file creates NO notification and NO message.
--
-- Two different things:
--   1. FIRST ARRIVAL capture (always on once applied): order_shipments only keeps the arrival of the current episode and a guide correction
--      erases it. order_shipment_arrivals keeps it, append-only. It is a record; it triggers nothing.
--   2. DETECTION (off by default): runs only on an explicit call to run_shalom_no_pickup_detection(account). There is no cron, route or
--      application caller. It needs ALL of: logistics_mvp_enabled, shalom_tracking_enabled, the detection switch, detect_from and the
--      DAY CRITERION (due_offset_days), which has NO DEFAULT because the business has not approved it:
--        D = Lima calendar date of the first arrival
--        15 -> due on D+15 (same day as the existing alert)
--        16 -> due on D+16, after 15 complete calendar days (D+1 .. D+15)   <- proposed
--
-- It never changes an order, payment, shipment, alert or message, and never resolves or reopens an incident.
-- ============================================================

CREATE TABLE IF NOT EXISTS public.shalom_no_pickup_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  -- NULL = criterion not approved: nothing is detected.
  due_offset_days SMALLINT,
  -- Arrivals before this are not examined. NULL = nothing is detected.
  detect_from TIMESTAMPTZ,
  -- Separate switch: record detections only, or also open AUD-10 incidents (which also needs logistics_incident_settings.enabled).
  open_incidents BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID,
  CONSTRAINT shalom_no_pickup_settings_offset CHECK (due_offset_days IS NULL OR due_offset_days IN (15, 16))
);

CREATE TABLE IF NOT EXISTS public.order_shipment_arrivals (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  identifier_version INTEGER NOT NULL,
  destination_episode INTEGER NOT NULL,
  -- Same short hash as order_shipment_events: identifies the guide without storing it.
  guide_hash TEXT NOT NULL,
  guide_masked TEXT NOT NULL,
  entered_at TIMESTAMPTZ NOT NULL,
  -- 'shalom' = date reported by Shalom; 'observed' = first time WACRM saw it at destination (never earlier than the real arrival).
  entered_source TEXT NOT NULL,
  arrival_date DATE NOT NULL,
  -- Shalom sent what looks like a date without a time: the later of the two possible calendar days was taken.
  date_ambiguous BOOLEAN NOT NULL,
  captured_by TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT order_shipment_arrivals_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_shipment_arrivals_once UNIQUE (order_id, identifier_version, destination_episode),
  CONSTRAINT order_shipment_arrivals_source CHECK (entered_source IN ('shalom', 'observed')),
  CONSTRAINT order_shipment_arrivals_captured CHECK (captured_by IN ('trigger', 'backfill'))
);
CREATE INDEX IF NOT EXISTS order_shipment_arrivals_guide_idx ON public.order_shipment_arrivals (account_id, order_id, guide_hash, arrival_date);

CREATE TABLE IF NOT EXISTS public.shalom_no_pickup_detections (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id UUID NOT NULL,
  guide_hash TEXT NOT NULL,
  guide_masked TEXT NOT NULL,
  identifier_version INTEGER NOT NULL,
  arrival_id UUID NOT NULL,
  arrival_date DATE NOT NULL,
  due_date DATE NOT NULL,
  offset_days SMALLINT NOT NULL,
  entered_source TEXT NOT NULL,
  date_ambiguous BOOLEAN NOT NULL,
  -- The existing day-15 alert of the episode, if there was one: a reference, never a second alert.
  existing_alert_id UUID,
  incident_id UUID,
  detected_at TIMESTAMPTZ NOT NULL,
  cleared_at TIMESTAMPTZ,
  cleared_reason TEXT,
  CONSTRAINT shalom_no_pickup_detections_order_fk FOREIGN KEY (order_id, account_id)
    REFERENCES public.order_confirmations (id, account_id) ON DELETE CASCADE,
  CONSTRAINT shalom_no_pickup_detections_incident_fk FOREIGN KEY (incident_id, account_id)
    REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE,
  -- ONE detection per order and guide, whatever the number of polls, runs or workers.
  CONSTRAINT shalom_no_pickup_detections_once UNIQUE (account_id, order_id, guide_hash),
  CONSTRAINT shalom_no_pickup_detections_reason CHECK (
    cleared_reason IS NULL OR cleared_reason IN ('picked_up', 'cancelled', 'closed', 'guide_changed', 'left_destination')),
  CONSTRAINT shalom_no_pickup_detections_shape CHECK ((cleared_at IS NULL) = (cleared_reason IS NULL))
);

ALTER TABLE public.shalom_no_pickup_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_shipment_arrivals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.shalom_no_pickup_detections ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.shalom_no_pickup_settings, public.order_shipment_arrivals, public.shalom_no_pickup_detections FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.shalom_no_pickup_settings, public.order_shipment_arrivals, public.shalom_no_pickup_detections TO authenticated, service_role;
GRANT INSERT, UPDATE ON public.shalom_no_pickup_settings TO service_role;

DROP POLICY IF EXISTS shalom_no_pickup_settings_select ON public.shalom_no_pickup_settings;
CREATE POLICY shalom_no_pickup_settings_select ON public.shalom_no_pickup_settings FOR SELECT USING (public.order_shipments_access(account_id));
DROP POLICY IF EXISTS order_shipment_arrivals_select ON public.order_shipment_arrivals;
CREATE POLICY order_shipment_arrivals_select ON public.order_shipment_arrivals FOR SELECT USING (public.order_shipments_access(account_id));
DROP POLICY IF EXISTS shalom_no_pickup_detections_select ON public.shalom_no_pickup_detections;
CREATE POLICY shalom_no_pickup_detections_select ON public.shalom_no_pickup_detections FOR SELECT USING (public.order_shipments_access(account_id));

-- Arrivals are history: same append-only guard as the other shipment history tables.
DROP TRIGGER IF EXISTS order_shipment_arrivals_guard ON public.order_shipment_arrivals;
CREATE TRIGGER order_shipment_arrivals_guard BEFORE UPDATE OR DELETE ON public.order_shipment_arrivals
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_append_only_guard();

-- ---------------------------------------------------------------
-- Dates. A Shalom value at exactly 00:00:00 UTC is what a date without time becomes when parsed; read in Lima it would fall on the PREVIOUS
-- day. In that case the written date is used (never earlier than the Lima reading, so never an earlier detection).
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.shalom_arrival_date_ambiguous(p_entered TIMESTAMPTZ, p_source TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT p_source = 'shalom' AND (p_entered AT TIME ZONE 'UTC')::time = TIME '00:00:00'
$$;
CREATE OR REPLACE FUNCTION public.shalom_arrival_date(p_entered TIMESTAMPTZ, p_source TEXT)
RETURNS DATE LANGUAGE sql STABLE SET search_path = public AS $$
  SELECT CASE WHEN public.shalom_arrival_date_ambiguous(p_entered, p_source) THEN (p_entered AT TIME ZONE 'UTC')::date
              ELSE (p_entered AT TIME ZONE 'America/Lima')::date END
$$;
ALTER FUNCTION public.shalom_arrival_date_ambiguous(TIMESTAMPTZ, TEXT) OWNER TO postgres;
ALTER FUNCTION public.shalom_arrival_date(TIMESTAMPTZ, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.shalom_arrival_date_ambiguous(TIMESTAMPTZ, TEXT) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.shalom_arrival_date(TIMESTAMPTZ, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------
-- Capture. Runs inside the transaction that applies the Shalom answer; it only inserts, and does nothing if the episode is already recorded.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.order_shipments_capture_arrival()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.logistic_status = 'at_destination' AND NEW.destination_entered_at IS NOT NULL THEN
    INSERT INTO public.order_shipment_arrivals
      (account_id, order_id, identifier_version, destination_episode, guide_hash, guide_masked, entered_at, entered_source, arrival_date,
       date_ambiguous, captured_by)
    VALUES
      (NEW.account_id, NEW.order_id, NEW.identifier_version, NEW.destination_episode,
       left(md5(NEW.tracking_number || '|' || NEW.tracking_code), 12), public.order_shipments_mask(NEW.tracking_number),
       NEW.destination_entered_at, COALESCE(NEW.destination_entered_source, 'observed'),
       public.shalom_arrival_date(NEW.destination_entered_at, COALESCE(NEW.destination_entered_source, 'observed')),
       public.shalom_arrival_date_ambiguous(NEW.destination_entered_at, COALESCE(NEW.destination_entered_source, 'observed')),
       'trigger')
    ON CONFLICT (order_id, identifier_version, destination_episode) DO NOTHING;
  END IF;
  RETURN NULL;
END; $$;
ALTER FUNCTION public.order_shipments_capture_arrival() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_shipments_capture_arrival() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS order_shipments_capture_arrival ON public.order_shipments;
CREATE TRIGGER order_shipments_capture_arrival AFTER INSERT OR UPDATE OF logistic_status, destination_entered_at ON public.order_shipments
  FOR EACH ROW EXECUTE FUNCTION public.order_shipments_capture_arrival();

-- Shipments whose arrival is still on the row. Arrivals already erased by an earlier guide correction cannot be recovered and are not guessed.
INSERT INTO public.order_shipment_arrivals
  (account_id, order_id, identifier_version, destination_episode, guide_hash, guide_masked, entered_at, entered_source, arrival_date,
   date_ambiguous, captured_by)
SELECT s.account_id, s.order_id, s.identifier_version, s.destination_episode,
       left(md5(s.tracking_number || '|' || s.tracking_code), 12), public.order_shipments_mask(s.tracking_number),
       s.destination_entered_at, COALESCE(s.destination_entered_source, 'observed'),
       public.shalom_arrival_date(s.destination_entered_at, COALESCE(s.destination_entered_source, 'observed')),
       public.shalom_arrival_date_ambiguous(s.destination_entered_at, COALESCE(s.destination_entered_source, 'observed')),
       'backfill'
  FROM public.order_shipments s
 WHERE s.destination_entered_at IS NOT NULL AND s.destination_episode >= 1
ON CONFLICT (order_id, identifier_version, destination_episode) DO NOTHING;

-- ---------------------------------------------------------------
-- Eligibility of every shipment of one account, for a given criterion. Read-only. Exactly one outcome per shipment, first match wins.
-- The arrival is the FIRST one recorded for the CURRENT guide, never the date of a later status change.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.shalom_no_pickup_evaluate(p_account UUID, p_offset INTEGER, p_now TIMESTAMPTZ DEFAULT now())
RETURNS TABLE (
  order_id UUID, identifier_version INTEGER, guide_hash TEXT, guide_masked TEXT, arrival_id UUID, arrival_date DATE, entered_at TIMESTAMPTZ,
  entered_source TEXT, date_ambiguous BOOLEAN, destination_episode INTEGER, due_date DATE, outcome TEXT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT s.order_id, s.identifier_version, g.hash, public.order_shipments_mask(s.tracking_number), a.id, a.arrival_date, a.entered_at,
         a.entered_source, a.date_ambiguous, a.destination_episode, a.arrival_date + p_offset,
         CASE
           WHEN EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = s.order_id) THEN 'cancelled'
           WHEN s.logistic_status = 'delivered' OR s.tracking_state = 'delivered'
             OR EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.account_id = p_account AND m.order_id = s.order_id) THEN 'picked_up'
           WHEN s.tracking_state = 'stopped'
             OR EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.account_id = p_account AND f.order_id = s.order_id AND f.cleared_at IS NULL) THEN 'closed'
           WHEN s.logistic_status IS DISTINCT FROM 'at_destination' THEN 'not_at_destination'
           WHEN a.id IS NULL THEN 'no_reliable_date'
           -- Shalom sometimes dates a delivery without flagging the order as delivered (pending confirmation with Shalom): not claimed either way.
           WHEN s.last_raw ->> 'entregado' = '[obj]' THEN 'delivery_ambiguous'
           WHEN s.tracking_state <> 'active' THEN 'tracking_attention'
           WHEN (p_now AT TIME ZONE 'America/Lima')::date < a.arrival_date + p_offset THEN 'not_due'
           -- "not picked up" needs a good answer from Shalom on or after the due day
           WHEN s.last_error_kind IS NOT NULL OR s.last_success_at IS NULL
             OR s.last_success_at < ((a.arrival_date + p_offset)::timestamp AT TIME ZONE 'America/Lima') THEN 'awaiting_confirmation'
           ELSE 'eligible'
         END
    FROM public.order_shipments s
    CROSS JOIN LATERAL (SELECT left(md5(s.tracking_number || '|' || s.tracking_code), 12) AS hash) g
    LEFT JOIN LATERAL (
      SELECT x.* FROM public.order_shipment_arrivals x
       WHERE x.account_id = p_account AND x.order_id = s.order_id AND x.guide_hash = g.hash
       ORDER BY x.arrival_date, x.entered_at, x.created_at, x.id
       LIMIT 1
    ) a ON TRUE
   WHERE s.account_id = p_account AND p_offset IN (15, 16)
$$;
ALTER FUNCTION public.shalom_no_pickup_evaluate(UUID, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.shalom_no_pickup_evaluate(UUID, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.shalom_no_pickup_evaluate(UUID, INTEGER, TIMESTAMPTZ) TO service_role;

-- ---------------------------------------------------------------
-- One explicit run for one account. System path (no actor). p_limit bounds new detections and new incident links.
-- ---------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.run_shalom_no_pickup_detection(p_account UUID, p_limit INTEGER DEFAULT 100, p_now TIMESTAMPTZ DEFAULT now())
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_system CONSTANT UUID := '00000000-0000-0000-0000-000000000000';
  v_cfg public.shalom_no_pickup_settings%ROWTYPE;
  v_type public.logistics_incident_types%ROWTYPE;
  v_incident public.logistics_incidents%ROWTYPE;
  v_incidents_on BOOLEAN;
  v_event UUID;
  v_key TEXT;
  v_cleared INTEGER := 0;
  v_detected INTEGER := 0;
  v_returned INTEGER := 0;
  v_created INTEGER := 0;
  v_linked INTEGER := 0;
  v_rows INTEGER;
  v_done INTEGER := 0;
  v_more BOOLEAN := FALSE;
  c RECORD;
BEGIN
  IF p_account IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 500 OR p_now IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_cfg FROM public.shalom_no_pickup_settings x WHERE x.account_id = p_account;
  IF v_cfg.enabled IS NOT TRUE
     OR NOT EXISTS (SELECT 1 FROM public.order_integration_settings o WHERE o.account_id = p_account AND o.logistics_mvp_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'disabled');
  END IF;
  IF v_cfg.due_offset_days IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'criterion_not_approved');
  END IF;
  IF v_cfg.detect_from IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'detect_from_required');
  END IF;
  -- a switched-off source must not look like "it was picked up"
  IF NOT EXISTS (SELECT 1 FROM public.order_shipment_settings s WHERE s.account_id = p_account AND s.shalom_tracking_enabled) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'source_disabled');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('shalom_no_pickup:' || p_account::text, 0));

  -- 1. detections whose condition ended for a KNOWN reason. Doubtful or pending states do not clear anything.
  UPDATE public.shalom_no_pickup_detections d
     SET cleared_at = p_now,
         cleared_reason = CASE
           WHEN e.outcome IN ('cancelled', 'picked_up', 'closed') THEN e.outcome
           WHEN e.guide_hash <> d.guide_hash THEN 'guide_changed'
           ELSE 'left_destination' END
    FROM public.shalom_no_pickup_evaluate(p_account, v_cfg.due_offset_days, p_now) e
   WHERE d.account_id = p_account AND d.order_id = e.order_id AND d.cleared_at IS NULL
     AND (e.outcome IN ('cancelled', 'picked_up', 'closed', 'not_at_destination') OR e.guide_hash <> d.guide_hash);
  GET DIAGNOSTICS v_cleared = ROW_COUNT;

  -- 2. new detections (or the same guide back after it had been cleared)
  FOR c IN
    SELECT e.*, d.id AS known
      FROM public.shalom_no_pickup_evaluate(p_account, v_cfg.due_offset_days, p_now) e
      LEFT JOIN public.shalom_no_pickup_detections d
        ON d.account_id = p_account AND d.order_id = e.order_id AND d.guide_hash = e.guide_hash
     WHERE e.outcome = 'eligible' AND e.entered_at >= v_cfg.detect_from AND (d.id IS NULL OR d.cleared_at IS NOT NULL)
     ORDER BY e.arrival_date, e.order_id
     LIMIT p_limit + 1
  LOOP
    IF v_done >= p_limit THEN
      v_more := TRUE;
      EXIT;
    END IF;
    v_done := v_done + 1;
    IF c.known IS NOT NULL THEN
      UPDATE public.shalom_no_pickup_detections SET cleared_at = NULL, cleared_reason = NULL WHERE id = c.known;
      v_returned := v_returned + 1;
    ELSE
      INSERT INTO public.shalom_no_pickup_detections
        (account_id, order_id, guide_hash, guide_masked, identifier_version, arrival_id, arrival_date, due_date, offset_days, entered_source,
         date_ambiguous, existing_alert_id, detected_at)
      VALUES
        (p_account, c.order_id, c.guide_hash, c.guide_masked, c.identifier_version, c.arrival_id, c.arrival_date, c.due_date,
         v_cfg.due_offset_days, c.entered_source, c.date_ambiguous,
         (SELECT al.id FROM public.order_shipment_alerts al
           WHERE al.account_id = p_account AND al.order_id = c.order_id AND al.destination_episode = c.destination_episode
             AND al.kind = 'destination_15d'),
         p_now)
      ON CONFLICT (account_id, order_id, guide_hash) DO NOTHING;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      v_detected := v_detected + v_rows;
    END IF;
  END LOOP;

  -- 3. incidents, only with BOTH switches on. A detection gets at most one incident, once; people resolve it.
  SELECT v_cfg.open_incidents AND EXISTS (SELECT 1 FROM public.logistics_incident_settings s WHERE s.account_id = p_account AND s.enabled)
    INTO v_incidents_on;
  IF v_incidents_on THEN
    SELECT * INTO v_type FROM public.logistics_incident_types t WHERE t.code = 'AUD-10';
    v_done := 0;
    FOR c IN
      SELECT d.*
        FROM public.shalom_no_pickup_detections d
        JOIN public.shalom_no_pickup_evaluate(p_account, v_cfg.due_offset_days, p_now) e
          ON e.order_id = d.order_id AND e.guide_hash = d.guide_hash AND e.outcome = 'eligible'
       WHERE d.account_id = p_account AND d.cleared_at IS NULL AND d.incident_id IS NULL
       ORDER BY d.arrival_date, d.order_id
       LIMIT p_limit + 1
    LOOP
      IF v_done >= p_limit THEN
        v_more := TRUE;
        EXIT;
      END IF;
      v_done := v_done + 1;
      v_key := 'shalom_guide:' || c.guide_hash;
      -- same lock as the human create / reopen functions, for the system cause and for the manual one (empty cause)
      PERFORM public.logistics_incidents_cause_lock(p_account, 'AUD-10', 'order', c.order_id, '');
      PERFORM public.logistics_incidents_cause_lock(p_account, 'AUD-10', 'order', c.order_id, v_key);

      SELECT * INTO v_incident FROM public.logistics_incidents i
       WHERE i.account_id = p_account AND i.type_code = 'AUD-10' AND i.subject_kind = 'order' AND i.subject_id = c.order_id
         AND i.status <> 'resolved'
       ORDER BY i.detected_at, i.id
       LIMIT 1;
      IF FOUND THEN
        v_linked := v_linked + 1;
      ELSE
        INSERT INTO public.logistics_incidents
          (account_id, type_code, subject_kind, subject_id, cause_key, order_id, priority, area, detected_at, created_by, updated_at)
        VALUES
          (p_account, 'AUD-10', 'order', c.order_id, v_key, c.order_id, v_type.default_priority, v_type.default_area, p_now, v_system, p_now)
        RETURNING * INTO v_incident;
        INSERT INTO public.logistics_incident_events
          (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, detail)
        VALUES
          (p_account, v_incident.id, 1, 'created', NULL, 'detected', v_system, 'system', 'system',
           jsonb_build_object('source', 'system', 'guide_hash', c.guide_hash, 'offset_days', c.offset_days))
        RETURNING id INTO v_event;
        PERFORM public.logistics_incidents_add_evidence_rows(p_account, v_incident.id, v_event, v_system,
          jsonb_build_array(jsonb_build_object('kind', 'note', 'note',
            'guide=' || c.guide_masked || ' arrival=' || c.arrival_date || ' due=' || c.due_date || ' date_source=' || c.entered_source
            || CASE WHEN c.date_ambiguous THEN ' date_without_time' ELSE '' END
            || CASE WHEN c.existing_alert_id IS NOT NULL THEN ' alert=' || c.existing_alert_id ELSE '' END)));
        v_created := v_created + 1;
      END IF;
      UPDATE public.shalom_no_pickup_detections SET incident_id = v_incident.id WHERE id = c.id;
    END LOOP;
  END IF;

  RETURN jsonb_build_object('ok', TRUE, 'detected', v_detected, 'returned', v_returned, 'cleared', v_cleared,
                            'incidents_created', v_created, 'incidents_linked', v_linked, 'has_more', v_more);
END; $$;
ALTER FUNCTION public.run_shalom_no_pickup_detection(UUID, INTEGER, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_shalom_no_pickup_detection(UUID, INTEGER, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.run_shalom_no_pickup_detection(UUID, INTEGER, TIMESTAMPTZ) TO service_role;
