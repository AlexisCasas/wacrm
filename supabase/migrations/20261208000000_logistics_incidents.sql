-- ============================================================
-- 20261208000000_logistics_incidents
--
-- Fase 3 · F3-01A: data model and management functions of LOGISTICS INCIDENTS. Purely additive: new tables, new functions, new triggers on the new
-- tables only. No existing table, column, policy, function or trigger is altered, and no function here writes to an order, payment, voucher,
-- shipment or conversation. Detection rules (F3-01B) and the inbox screen (F3-01C) are NOT part of this file.
--
--   1. logistics_incident_types      catalogue AUD-01..AUD-14 (global, read-only for users).
--   2. logistics_incident_settings   per-account switch. Absent row or enabled = FALSE: every function refuses and nothing is readable.
--   3. logistics_incidents           current state: detected -> in_progress -> resolved -> (reopen) detected.
--   4. logistics_incident_events     append-only history, one row per change, written in the same transaction as the change.
--   5. logistics_incident_evidence   append-only evidence (a note, or a reference to an existing row of the SAME account).
--   6. logistics_incident_requests   idempotency ledger of the mutating functions.
--
-- Orders and documents are referenced WITHOUT a foreign key, on purpose: an incident and its history must neither block a future deletion of a
-- confirmed order nor disappear with it. The account boundary is checked on insert (functions and guard trigger). Deleting the whole account
-- still removes everything.
--
-- Access: reading needs logistics_mvp_enabled + incidents enabled + operational_role logistics|supervisor + account_role agent+ (commercial,
-- no area and viewers see nothing). Writing is only possible through the SECURITY DEFINER functions, executable by service_role, which
-- re-validate the actor in the database. service_role has no direct write privilege on the incident tables.
-- ============================================================

-- ---------------------------------------------------------------
-- 1. Catalogue. default_priority / default_area are PROVISIONAL (severity and thresholds are still to be validated by the business).
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.logistics_incident_types (
  code TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  subject_kinds TEXT[] NOT NULL,
  default_priority TEXT NOT NULL,
  default_area TEXT NOT NULL,
  CONSTRAINT logistics_incident_types_code_form CHECK (code ~ '^AUD-[0-9]{2}$'),
  CONSTRAINT logistics_incident_types_kinds CHECK (cardinality(subject_kinds) >= 1 AND subject_kinds <@ ARRAY['order', 'document']),
  CONSTRAINT logistics_incident_types_priority CHECK (default_priority IN ('low', 'medium', 'high')),
  CONSTRAINT logistics_incident_types_area CHECK (default_area IN ('commercial', 'logistics', 'supervisor'))
);

INSERT INTO public.logistics_incident_types (code, title, subject_kinds, default_priority, default_area) VALUES
  ('AUD-01', 'Voucher sin pedido',                    ARRAY['document'],          'medium', 'logistics'),
  ('AUD-02', 'Match ambiguo',                         ARRAY['document'],          'medium', 'logistics'),
  ('AUD-03', 'Error OCR',                             ARRAY['document'],          'medium', 'logistics'),
  ('AUD-04', 'Datos incompletos',                     ARRAY['order'],             'medium', 'logistics'),
  ('AUD-05', 'Confirmado sin avance',                 ARRAY['order'],             'medium', 'logistics'),
  ('AUD-06', 'Voucher sin embalaje',                  ARRAY['order'],             'medium', 'logistics'),
  ('AUD-07', 'Plantilla fallida',                     ARRAY['order'],             'medium', 'logistics'),
  ('AUD-08', 'No encontrado en Shalom',               ARRAY['order'],             'high',   'logistics'),
  ('AUD-09', 'Seguimiento desactualizado',            ARRAY['order'],             'medium', 'logistics'),
  ('AUD-10', 'No recogido',                           ARRAY['order'],             'high',   'commercial'),
  ('AUD-11', 'Pago incierto',                         ARRAY['order'],             'high',   'supervisor'),
  ('AUD-12', 'Cancelación tardía',                    ARRAY['order'],             'high',   'supervisor'),
  ('AUD-13', 'Asociación incongruente o duplicada',   ARRAY['order', 'document'], 'medium', 'logistics'),
  ('AUD-14', 'Entregado con saldo pendiente',         ARRAY['order'],             'medium', 'logistics')
ON CONFLICT (code) DO UPDATE
  SET title = EXCLUDED.title, subject_kinds = EXCLUDED.subject_kinds, default_priority = EXCLUDED.default_priority, default_area = EXCLUDED.default_area;

-- ---------------------------------------------------------------
-- 2. Per-account switch. No row is inserted by this migration: every account stays OFF.
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.logistics_incident_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  enabled BOOLEAN NOT NULL DEFAULT FALSE,
  -- Reserved for the F3-01B rules: orders older than this are not examined. Manual incidents are not restricted by it.
  detect_from TIMESTAMPTZ,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by UUID
);

-- ---------------------------------------------------------------
-- 3. Incidents
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.logistics_incidents (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  type_code TEXT NOT NULL REFERENCES public.logistics_incident_types(code),
  subject_kind TEXT NOT NULL,
  subject_id UUID NOT NULL,
  -- Distinguishes several causes of the same type on the same subject (e.g. a destination episode). Empty = the only cause.
  cause_key TEXT NOT NULL DEFAULT '',
  -- Snapshot at creation, no foreign key (see header).
  order_id UUID,
  document_id UUID,
  status TEXT NOT NULL DEFAULT 'detected',
  priority TEXT NOT NULL,
  area TEXT NOT NULL,
  assignee_user_id UUID,
  assignee_name TEXT,
  cause TEXT,
  action TEXT,
  resolution TEXT,
  detected_at TIMESTAMPTZ NOT NULL,
  started_at TIMESTAMPTZ,
  resolved_at TIMESTAMPTZ,
  resolved_by UUID,
  resolved_by_name TEXT,
  reopen_count INTEGER NOT NULL DEFAULT 0,
  row_version INTEGER NOT NULL DEFAULT 1,
  created_by UUID NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),

  CONSTRAINT logistics_incidents_id_account UNIQUE (id, account_id),
  CONSTRAINT logistics_incidents_subject CHECK (
    (subject_kind = 'order' AND order_id IS NOT NULL AND order_id = subject_id AND document_id IS NULL)
    OR (subject_kind = 'document' AND document_id IS NOT NULL AND document_id = subject_id)
  ),
  CONSTRAINT logistics_incidents_status CHECK (status IN ('detected', 'in_progress', 'resolved')),
  CONSTRAINT logistics_incidents_priority CHECK (priority IN ('low', 'medium', 'high')),
  CONSTRAINT logistics_incidents_area CHECK (area IN ('commercial', 'logistics', 'supervisor')),
  CONSTRAINT logistics_incidents_text CHECK (
    cause_key ~ '^[a-z0-9_.:-]{0,100}$'
    AND (cause IS NULL OR char_length(cause) <= 500)
    AND (action IS NULL OR char_length(action) <= 500)
    AND (resolution IS NULL OR char_length(resolution) BETWEEN 1 AND 500)
  ),
  CONSTRAINT logistics_incidents_shape CHECK (
    (status = 'detected' AND assignee_user_id IS NULL AND started_at IS NULL AND resolved_at IS NULL AND resolved_by IS NULL AND resolution IS NULL)
    OR (status = 'in_progress' AND assignee_user_id IS NOT NULL AND started_at IS NOT NULL AND resolved_at IS NULL AND resolved_by IS NULL AND resolution IS NULL)
    OR (status = 'resolved' AND assignee_user_id IS NOT NULL AND resolved_at IS NOT NULL AND resolved_by IS NOT NULL AND resolution IS NOT NULL)
  ),
  CONSTRAINT logistics_incidents_counters CHECK (reopen_count >= 0 AND row_version >= 1)
);

-- At most ONE active incident per account, type, subject and cause. Resolved ones are kept and do not block a new one.
CREATE UNIQUE INDEX IF NOT EXISTS logistics_incidents_one_active
  ON public.logistics_incidents (account_id, type_code, subject_kind, subject_id, cause_key) WHERE status <> 'resolved';
CREATE INDEX IF NOT EXISTS logistics_incidents_queue_idx ON public.logistics_incidents (account_id, status, detected_at DESC);
CREATE INDEX IF NOT EXISTS logistics_incidents_order_idx ON public.logistics_incidents (account_id, order_id) WHERE order_id IS NOT NULL;

-- ---------------------------------------------------------------
-- 4. History (append-only). version = the incident's row_version after the change, so the order of the history is strict.
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.logistics_incident_events (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  incident_id UUID NOT NULL,
  version INTEGER NOT NULL,
  event_type TEXT NOT NULL,
  from_status TEXT,
  to_status TEXT NOT NULL,
  actor_user_id UUID NOT NULL,   -- no FK on purpose: the history survives the user
  actor_name TEXT NOT NULL,
  actor_role TEXT NOT NULL,
  reason TEXT,
  detail JSONB NOT NULL DEFAULT '{}'::jsonb,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),

  CONSTRAINT logistics_incident_events_incident_fk FOREIGN KEY (incident_id, account_id)
    REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE,
  CONSTRAINT logistics_incident_events_version UNIQUE (incident_id, version),
  CONSTRAINT logistics_incident_events_scope UNIQUE (id, incident_id, account_id),
  CONSTRAINT logistics_incident_events_type CHECK (event_type IN ('created', 'assigned', 'reassigned', 'resolved', 'reopened', 'evidence_added')),
  CONSTRAINT logistics_incident_events_shape CHECK (
    (reason IS NULL OR char_length(reason) <= 500) AND jsonb_typeof(detail) = 'object' AND octet_length(detail::text) <= 8000
  )
);

-- ---------------------------------------------------------------
-- 5. Evidence (append-only). Each row hangs from the event that added it.
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.logistics_incident_evidence (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  incident_id UUID NOT NULL,
  event_id UUID NOT NULL,
  kind TEXT NOT NULL,
  ref_id UUID,                   -- no FK on purpose (see header); validated against the account on insert
  note TEXT,
  created_by UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),

  CONSTRAINT logistics_incident_evidence_incident_fk FOREIGN KEY (incident_id, account_id)
    REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE,
  CONSTRAINT logistics_incident_evidence_event_fk FOREIGN KEY (event_id, incident_id, account_id)
    REFERENCES public.logistics_incident_events (id, incident_id, account_id) ON DELETE CASCADE,
  CONSTRAINT logistics_incident_evidence_kind CHECK (kind IN ('note', 'order_document', 'message', 'logistics_event', 'shipment_event', 'payment')),
  CONSTRAINT logistics_incident_evidence_shape CHECK (
    (note IS NULL OR char_length(btrim(note)) BETWEEN 1 AND 1000)
    AND ((kind = 'note' AND ref_id IS NULL AND note IS NOT NULL) OR (kind <> 'note' AND ref_id IS NOT NULL))
  )
);
CREATE INDEX IF NOT EXISTS logistics_incident_evidence_incident_idx ON public.logistics_incident_evidence (incident_id, created_at);

-- ---------------------------------------------------------------
-- 6. Idempotency ledger: one row per accepted request_key of an account.
-- ---------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.logistics_incident_requests (
  account_id UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  request_key TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  incident_id UUID NOT NULL,
  actor_user_id UUID NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, request_key),
  CONSTRAINT logistics_incident_requests_incident_fk FOREIGN KEY (incident_id, account_id)
    REFERENCES public.logistics_incidents (id, account_id) ON DELETE CASCADE,
  CONSTRAINT logistics_incident_requests_key CHECK (btrim(request_key) <> '' AND char_length(request_key) <= 100)
);

-- ============================================================
-- GUARDS (apply to every role, including the table owner)
-- ============================================================

-- A row can only disappear when its account is already gone (FK cascade of an account deletion).
CREATE OR REPLACE FUNCTION public.logistics_incidents_delete_guard()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.accounts a WHERE a.id = OLD.account_id) THEN
    RAISE EXCEPTION 'logistics incident history cannot be deleted' USING ERRCODE = '42501';
  END IF;
  RETURN OLD;
END; $$;
ALTER FUNCTION public.logistics_incidents_delete_guard() OWNER TO postgres;

CREATE OR REPLACE FUNCTION public.logistics_incidents_append_only_guard()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION '% is append-only', TG_TABLE_NAME USING ERRCODE = '42501';
END; $$;
ALTER FUNCTION public.logistics_incidents_append_only_guard() OWNER TO postgres;

CREATE OR REPLACE FUNCTION public.logistics_incidents_guard()
RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.status <> 'detected' OR NEW.row_version <> 1 OR NEW.reopen_count <> 0 THEN
      RAISE EXCEPTION 'an incident starts as detected' USING ERRCODE = '22023';
    END IF;
    IF NEW.order_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.id = NEW.order_id AND o.account_id = NEW.account_id) THEN
      RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
    END IF;
    IF NEW.document_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.id = NEW.document_id AND d.account_id = NEW.account_id) THEN
      RAISE EXCEPTION 'document does not belong to the account' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.account_id IS DISTINCT FROM OLD.account_id OR NEW.type_code IS DISTINCT FROM OLD.type_code
     OR NEW.subject_kind IS DISTINCT FROM OLD.subject_kind OR NEW.subject_id IS DISTINCT FROM OLD.subject_id OR NEW.cause_key IS DISTINCT FROM OLD.cause_key
     OR NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.document_id IS DISTINCT FROM OLD.document_id
     OR NEW.detected_at IS DISTINCT FROM OLD.detected_at OR NEW.created_by IS DISTINCT FROM OLD.created_by THEN
    RAISE EXCEPTION 'incident identity is immutable' USING ERRCODE = '42501';
  END IF;
  IF NEW.row_version <> OLD.row_version + 1 THEN
    RAISE EXCEPTION 'row_version must increase by one' USING ERRCODE = '22023';
  END IF;
  IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
    (OLD.status = 'detected' AND NEW.status = 'in_progress')
    OR (OLD.status = 'in_progress' AND NEW.status = 'resolved')
    OR (OLD.status = 'resolved' AND NEW.status = 'detected')
  ) THEN
    RAISE EXCEPTION 'illegal incident status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
  END IF;
  RETURN NEW;
END; $$;
ALTER FUNCTION public.logistics_incidents_guard() OWNER TO postgres;

DROP TRIGGER IF EXISTS logistics_incidents_guard ON public.logistics_incidents;
CREATE TRIGGER logistics_incidents_guard BEFORE INSERT OR UPDATE ON public.logistics_incidents
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_guard();
DROP TRIGGER IF EXISTS logistics_incidents_delete_guard ON public.logistics_incidents;
CREATE TRIGGER logistics_incidents_delete_guard BEFORE DELETE ON public.logistics_incidents
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_delete_guard();

DROP TRIGGER IF EXISTS logistics_incident_events_no_update ON public.logistics_incident_events;
CREATE TRIGGER logistics_incident_events_no_update BEFORE UPDATE ON public.logistics_incident_events
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_append_only_guard();
DROP TRIGGER IF EXISTS logistics_incident_events_delete_guard ON public.logistics_incident_events;
CREATE TRIGGER logistics_incident_events_delete_guard BEFORE DELETE ON public.logistics_incident_events
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_delete_guard();

DROP TRIGGER IF EXISTS logistics_incident_evidence_no_update ON public.logistics_incident_evidence;
CREATE TRIGGER logistics_incident_evidence_no_update BEFORE UPDATE ON public.logistics_incident_evidence
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_append_only_guard();
DROP TRIGGER IF EXISTS logistics_incident_evidence_delete_guard ON public.logistics_incident_evidence;
CREATE TRIGGER logistics_incident_evidence_delete_guard BEFORE DELETE ON public.logistics_incident_evidence
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_delete_guard();

DROP TRIGGER IF EXISTS logistics_incident_requests_no_update ON public.logistics_incident_requests;
CREATE TRIGGER logistics_incident_requests_no_update BEFORE UPDATE ON public.logistics_incident_requests
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_append_only_guard();
DROP TRIGGER IF EXISTS logistics_incident_requests_delete_guard ON public.logistics_incident_requests;
CREATE TRIGGER logistics_incident_requests_delete_guard BEFORE DELETE ON public.logistics_incident_requests
  FOR EACH ROW EXECUTE FUNCTION public.logistics_incidents_delete_guard();

-- ============================================================
-- ACCESS, RLS AND GRANTS
-- ============================================================

CREATE OR REPLACE FUNCTION public.logistics_incidents_access(p_account_id UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.order_logistics_access(p_account_id)
     AND COALESCE((SELECT s.enabled FROM public.logistics_incident_settings s WHERE s.account_id = p_account_id), FALSE)
$$;
ALTER FUNCTION public.logistics_incidents_access(UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incidents_access(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.logistics_incidents_access(UUID) TO authenticated, service_role;

ALTER TABLE public.logistics_incident_types ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incident_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incidents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incident_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incident_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.logistics_incident_requests ENABLE ROW LEVEL SECURITY;

-- Explicit in both directions: do not depend on the project's default privileges.
REVOKE ALL ON public.logistics_incident_types, public.logistics_incident_settings, public.logistics_incidents, public.logistics_incident_events,
  public.logistics_incident_evidence, public.logistics_incident_requests FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.logistics_incident_types, public.logistics_incident_settings, public.logistics_incidents, public.logistics_incident_events,
  public.logistics_incident_evidence TO authenticated, service_role;
GRANT SELECT ON public.logistics_incident_requests TO service_role;
-- The switch is operated by the backend / operator; there is no user-facing write path in F3-01A.
GRANT INSERT, UPDATE ON public.logistics_incident_settings TO service_role;

DROP POLICY IF EXISTS logistics_incident_types_select ON public.logistics_incident_types;
CREATE POLICY logistics_incident_types_select ON public.logistics_incident_types FOR SELECT TO authenticated USING (TRUE);
DROP POLICY IF EXISTS logistics_incident_settings_select ON public.logistics_incident_settings;
CREATE POLICY logistics_incident_settings_select ON public.logistics_incident_settings FOR SELECT USING (public.order_logistics_access(account_id));
DROP POLICY IF EXISTS logistics_incidents_select ON public.logistics_incidents;
CREATE POLICY logistics_incidents_select ON public.logistics_incidents FOR SELECT USING (public.logistics_incidents_access(account_id));
DROP POLICY IF EXISTS logistics_incident_events_select ON public.logistics_incident_events;
CREATE POLICY logistics_incident_events_select ON public.logistics_incident_events FOR SELECT USING (public.logistics_incidents_access(account_id));
DROP POLICY IF EXISTS logistics_incident_evidence_select ON public.logistics_incident_evidence;
CREATE POLICY logistics_incident_evidence_select ON public.logistics_incident_evidence FOR SELECT USING (public.logistics_incidents_access(account_id));

-- ============================================================
-- INTERNAL HELPERS (no role may call them directly)
-- ============================================================

-- Re-validates (account, actor) in the database: PR-04's check (profile of that account, logistics_mvp_enabled, logistics|supervisor area, agent+)
-- plus the incidents switch.
CREATE OR REPLACE FUNCTION public.logistics_incidents_actor(p_account UUID, p_actor UUID, OUT actor_name TEXT, OUT actor_role TEXT)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  actor_name := public.order_logistics_actor(p_account, p_actor);
  IF NOT COALESCE((SELECT s.enabled FROM public.logistics_incident_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  SELECT p.operational_role::text INTO actor_role FROM public.profiles p WHERE p.user_id = p_actor AND p.account_id = p_account;
END; $$;
ALTER FUNCTION public.logistics_incidents_actor(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incidents_actor(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- Serializes a request key, then answers a replay. NULL = not seen. The same key with other parameters or another actor is refused.
CREATE OR REPLACE FUNCTION public.logistics_incidents_replay(p_account UUID, p_actor UUID, p_request_key TEXT, p_hash TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r public.logistics_incident_requests%ROWTYPE;
  i public.logistics_incidents%ROWTYPE;
BEGIN
  IF p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('logistics_incident_request:' || p_account::text || ':' || p_request_key, 0));
  SELECT * INTO r FROM public.logistics_incident_requests x WHERE x.account_id = p_account AND x.request_key = p_request_key;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  IF r.request_hash <> p_hash OR r.actor_user_id <> p_actor THEN
    RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = r.incident_id AND x.account_id = p_account;
  RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'created', FALSE, 'changed', FALSE,
                            'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
END; $$;
ALTER FUNCTION public.logistics_incidents_replay(UUID, UUID, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incidents_replay(UUID, UUID, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- Serializes creation / reopening of one (type, subject, cause).
CREATE OR REPLACE FUNCTION public.logistics_incidents_cause_lock(p_account UUID, p_type TEXT, p_kind TEXT, p_subject UUID, p_cause_key TEXT)
RETURNS VOID
LANGUAGE sql
SET search_path = public
AS $$
  SELECT pg_advisory_xact_lock(hashtextextended('logistics_incident:' || p_account::text || ':' || p_type || ':' || p_kind || ':' || p_subject::text || ':' || p_cause_key, 0))
$$;
ALTER FUNCTION public.logistics_incidents_cause_lock(UUID, TEXT, TEXT, UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incidents_cause_lock(UUID, TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- Inserts the evidence of one event. p_evidence: NULL or an array of up to 10 {"kind": ..., "ref_id": uuid, "note": text}.
-- A reference must be a row of the SAME account; a foreign and a missing id are indistinguishable (42501). Returns the number inserted.
CREATE OR REPLACE FUNCTION public.logistics_incidents_add_evidence_rows(p_account UUID, p_incident UUID, p_event UUID, p_actor UUID, p_evidence JSONB)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  item JSONB;
  v_kind TEXT;
  v_ref UUID;
  v_note TEXT;
  v_found BOOLEAN;
  v_count INTEGER := 0;
BEGIN
  IF p_evidence IS NULL THEN
    RETURN 0;
  END IF;
  IF (CASE WHEN jsonb_typeof(p_evidence) = 'array' THEN jsonb_array_length(p_evidence) > 10 ELSE TRUE END) THEN
    RAISE EXCEPTION 'invalid_evidence' USING ERRCODE = '22023';
  END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(p_evidence) LOOP
    IF (CASE WHEN jsonb_typeof(item) = 'object' THEN (item - 'kind' - 'ref_id' - 'note') <> '{}'::jsonb ELSE TRUE END) THEN
      RAISE EXCEPTION 'invalid_evidence' USING ERRCODE = '22023';
    END IF;
    v_kind := item ->> 'kind';
    v_note := NULLIF(btrim(item ->> 'note'), '');
    IF v_kind IS NULL OR v_kind NOT IN ('note', 'order_document', 'message', 'logistics_event', 'shipment_event', 'payment')
       OR char_length(v_note) > 1000
       OR (v_kind = 'note' AND (v_note IS NULL OR item ->> 'ref_id' IS NOT NULL))
       OR (v_kind <> 'note' AND COALESCE(item ->> 'ref_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
      RAISE EXCEPTION 'invalid_evidence' USING ERRCODE = '22023';
    END IF;
    v_ref := (item ->> 'ref_id')::uuid;
    v_found := CASE v_kind
      WHEN 'note' THEN TRUE
      WHEN 'order_document' THEN EXISTS (SELECT 1 FROM public.order_documents x WHERE x.id = v_ref AND x.account_id = p_account)
      WHEN 'message' THEN EXISTS (SELECT 1 FROM public.messages m JOIN public.conversations c ON c.id = m.conversation_id WHERE m.id = v_ref AND c.account_id = p_account)
      WHEN 'logistics_event' THEN EXISTS (SELECT 1 FROM public.order_logistics_events x WHERE x.id = v_ref AND x.account_id = p_account)
      WHEN 'shipment_event' THEN EXISTS (SELECT 1 FROM public.order_shipment_events x WHERE x.id = v_ref AND x.account_id = p_account)
      WHEN 'payment' THEN EXISTS (SELECT 1 FROM public.order_payments x WHERE x.id = v_ref AND x.account_id = p_account)
    END;
    IF NOT v_found THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
    INSERT INTO public.logistics_incident_evidence (account_id, incident_id, event_id, kind, ref_id, note, created_by)
    VALUES (p_account, p_incident, p_event, v_kind, v_ref, v_note, p_actor);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END; $$;
ALTER FUNCTION public.logistics_incidents_add_evidence_rows(UUID, UUID, UUID, UUID, JSONB) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incidents_add_evidence_rows(UUID, UUID, UUID, UUID, JSONB) FROM PUBLIC, anon, authenticated, service_role;

-- History row + evidence + idempotency record of one accepted change. Same transaction as the change itself.
CREATE OR REPLACE FUNCTION public.logistics_incidents_record(
  p_account UUID, p_incident UUID, p_version INTEGER, p_type TEXT, p_from TEXT, p_to TEXT,
  p_actor UUID, p_actor_name TEXT, p_actor_role TEXT, p_reason TEXT, p_detail JSONB, p_evidence JSONB, p_request_key TEXT, p_hash TEXT
) RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_event UUID;
BEGIN
  INSERT INTO public.logistics_incident_events
    (account_id, incident_id, version, event_type, from_status, to_status, actor_user_id, actor_name, actor_role, reason, detail)
  VALUES
    (p_account, p_incident, p_version, p_type, p_from, p_to, p_actor, p_actor_name, p_actor_role, p_reason, COALESCE(p_detail, '{}'::jsonb))
  RETURNING id INTO v_event;
  PERFORM public.logistics_incidents_add_evidence_rows(p_account, p_incident, v_event, p_actor, p_evidence);
  INSERT INTO public.logistics_incident_requests (account_id, request_key, request_hash, incident_id, actor_user_id)
  VALUES (p_account, p_request_key, p_hash, p_incident, p_actor);
END; $$;
ALTER FUNCTION public.logistics_incidents_record(UUID, UUID, INTEGER, TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, JSONB, JSONB, TEXT, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.logistics_incidents_record(UUID, UUID, INTEGER, TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, JSONB, JSONB, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- ============================================================
-- PUBLIC FUNCTIONS (service_role only). Authorization / shape errors RAISE; business refusals return {"ok": false, "reason": ...} and change nothing.
-- ============================================================

CREATE OR REPLACE FUNCTION public.create_logistics_incident(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_type TEXT, p_subject_kind TEXT, p_subject_id UUID,
  p_cause_key TEXT DEFAULT '', p_cause TEXT DEFAULT NULL, p_priority TEXT DEFAULT NULL, p_area TEXT DEFAULT NULL,
  p_evidence JSONB DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  t public.logistics_incident_types%ROWTYPE;
  i public.logistics_incidents%ROWTYPE;
  v_key TEXT := COALESCE(p_cause_key, '');
  v_cause TEXT := NULLIF(btrim(p_cause), '');
  v_hash TEXT;
  v_replay JSONB;
  v_order UUID;
  v_document UUID;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  v_hash := md5(jsonb_build_array('create', p_type, p_subject_kind, p_subject_id, v_key, v_cause, p_priority, p_area, p_evidence)::text);
  v_replay := public.logistics_incidents_replay(p_account, p_actor, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;

  SELECT * INTO t FROM public.logistics_incident_types x WHERE x.code = p_type;
  IF NOT FOUND OR p_subject_id IS NULL OR p_subject_kind IS NULL OR NOT (p_subject_kind = ANY (t.subject_kinds))
     OR v_key !~ '^[a-z0-9_.:-]{0,100}$' OR char_length(v_cause) > 500
     OR (p_priority IS NOT NULL AND p_priority NOT IN ('low', 'medium', 'high'))
     OR (p_area IS NOT NULL AND p_area NOT IN ('commercial', 'logistics', 'supervisor')) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  IF p_subject_kind = 'order' THEN
    PERFORM public.order_logistics_require_order(p_account, p_subject_id);
    v_order := p_subject_id;
  ELSE
    SELECT d.id, d.order_id INTO v_document, v_order FROM public.order_documents d
     WHERE d.id = p_subject_id AND d.account_id = p_account AND d.kind = 'voucher';
    IF v_document IS NULL THEN
      RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
    END IF;
  END IF;

  PERFORM public.logistics_incidents_cause_lock(p_account, p_type, p_subject_kind, p_subject_id, v_key);
  SELECT * INTO i FROM public.logistics_incidents x
   WHERE x.account_id = p_account AND x.type_code = p_type AND x.subject_kind = p_subject_kind AND x.subject_id = p_subject_id
     AND x.cause_key = v_key AND x.status <> 'resolved';
  IF FOUND THEN
    -- Already active: nothing changes. The key is remembered, so retrying it after a resolution does not open a second incident.
    INSERT INTO public.logistics_incident_requests (account_id, request_key, request_hash, incident_id, actor_user_id)
    VALUES (p_account, p_request_key, v_hash, i.id, p_actor);
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'changed', FALSE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
  END IF;

  INSERT INTO public.logistics_incidents
    (account_id, type_code, subject_kind, subject_id, cause_key, order_id, document_id, priority, area, cause, detected_at, created_by, updated_at)
  VALUES
    (p_account, p_type, p_subject_kind, p_subject_id, v_key, v_order, v_document, COALESCE(p_priority, t.default_priority),
     COALESCE(p_area, t.default_area), v_cause, p_now, p_actor, p_now)
  RETURNING * INTO i;
  PERFORM public.logistics_incidents_record(p_account, i.id, 1, 'created', NULL, 'detected', p_actor, a.actor_name, a.actor_role, v_cause,
    jsonb_build_object('priority', i.priority, 'area', i.area), p_evidence, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'changed', TRUE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
END; $$;
ALTER FUNCTION public.create_logistics_incident(UUID, UUID, TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.create_logistics_incident(UUID, UUID, TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_logistics_incident(UUID, UUID, TEXT, TEXT, TEXT, UUID, TEXT, TEXT, TEXT, TEXT, JSONB, TIMESTAMPTZ) TO service_role;

-- detected -> in_progress, or reassignment while in_progress. Logistics may only take for themselves an incident that is free or already theirs;
-- a Supervisor assigns or reassigns anyone. The assignee must be a logistics / supervisor member (agent+) of the account.
CREATE OR REPLACE FUNCTION public.assign_logistics_incident(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_incident UUID, p_expected_version INTEGER, p_assignee UUID,
  p_action TEXT DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  i public.logistics_incidents%ROWTYPE;
  v_action TEXT := NULLIF(btrim(p_action), '');
  v_assignee_name TEXT;
  v_hash TEXT;
  v_replay JSONB;
  v_event TEXT;
  v_previous UUID;
  v_from TEXT;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  v_hash := md5(jsonb_build_array('assign', p_incident, p_expected_version, p_assignee, v_action)::text);
  v_replay := public.logistics_incidents_replay(p_account, p_actor, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;
  IF p_assignee IS NULL OR char_length(v_action) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = p_incident AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_expected_version IS DISTINCT FROM i.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', i.row_version);
  END IF;
  IF i.status = 'resolved' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'resolved', 'row_version', i.row_version);
  END IF;
  IF a.actor_role <> 'supervisor' AND (p_assignee <> p_actor OR (i.assignee_user_id IS NOT NULL AND i.assignee_user_id <> p_actor)) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'supervisor_required', 'row_version', i.row_version);
  END IF;
  SELECT COALESCE(NULLIF(btrim(p.full_name), ''), NULLIF(btrim(p.email), ''), 'unknown') INTO v_assignee_name
    FROM public.profiles p
   WHERE p.user_id = p_assignee AND p.account_id = p_account
     AND p.operational_role IN ('logistics', 'supervisor') AND p.account_role IN ('owner', 'admin', 'agent');
  IF v_assignee_name IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_assignee', 'row_version', i.row_version);
  END IF;

  v_previous := i.assignee_user_id;
  v_from := i.status;
  v_event := CASE WHEN v_from = 'detected' THEN 'assigned' ELSE 'reassigned' END;
  UPDATE public.logistics_incidents
     SET status = 'in_progress', assignee_user_id = p_assignee, assignee_name = v_assignee_name, action = COALESCE(v_action, action),
         started_at = COALESCE(started_at, p_now), updated_at = p_now, row_version = row_version + 1
   WHERE id = i.id
  RETURNING * INTO i;
  PERFORM public.logistics_incidents_record(p_account, i.id, i.row_version, v_event, v_from, i.status, p_actor, a.actor_name, a.actor_role, v_action,
    jsonb_build_object('assignee_user_id', p_assignee, 'previous_assignee_user_id', v_previous), NULL, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
END; $$;
ALTER FUNCTION public.assign_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, UUID, TEXT, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.assign_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, UUID, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assign_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, UUID, TEXT, TIMESTAMPTZ) TO service_role;

-- in_progress -> resolved, with a written resolution. Logistics resolves its own incidents; a Supervisor resolves any.
CREATE OR REPLACE FUNCTION public.resolve_logistics_incident(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_incident UUID, p_expected_version INTEGER, p_resolution TEXT,
  p_evidence JSONB DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  i public.logistics_incidents%ROWTYPE;
  v_resolution TEXT := NULLIF(btrim(p_resolution), '');
  v_hash TEXT;
  v_replay JSONB;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  v_hash := md5(jsonb_build_array('resolve', p_incident, p_expected_version, v_resolution, p_evidence)::text);
  v_replay := public.logistics_incidents_replay(p_account, p_actor, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;
  IF v_resolution IS NULL OR char_length(v_resolution) > 500 THEN
    RAISE EXCEPTION 'resolution_required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = p_incident AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_expected_version IS DISTINCT FROM i.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', i.row_version);
  END IF;
  IF i.status <> 'in_progress' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_in_progress', 'row_version', i.row_version);
  END IF;
  IF a.actor_role <> 'supervisor' AND i.assignee_user_id <> p_actor THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'supervisor_required', 'row_version', i.row_version);
  END IF;

  UPDATE public.logistics_incidents
     SET status = 'resolved', resolution = v_resolution, resolved_at = p_now, resolved_by = p_actor, resolved_by_name = a.actor_name,
         updated_at = p_now, row_version = row_version + 1
   WHERE id = i.id
  RETURNING * INTO i;
  PERFORM public.logistics_incidents_record(p_account, i.id, i.row_version, 'resolved', 'in_progress', i.status, p_actor, a.actor_name, a.actor_role,
    v_resolution, jsonb_build_object('assignee_user_id', i.assignee_user_id), p_evidence, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
END; $$;
ALTER FUNCTION public.resolve_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, JSONB, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, JSONB, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, JSONB, TIMESTAMPTZ) TO service_role;

-- resolved -> detected, with a reason AND at least one piece of evidence. The previous resolution stays in the history.
CREATE OR REPLACE FUNCTION public.reopen_logistics_incident(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_incident UUID, p_expected_version INTEGER, p_reason TEXT,
  p_evidence JSONB, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  i public.logistics_incidents%ROWTYPE;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_hash TEXT;
  v_replay JSONB;
  v_other UUID;
  v_detail JSONB;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  v_hash := md5(jsonb_build_array('reopen', p_incident, p_expected_version, v_reason, p_evidence)::text);
  v_replay := public.logistics_incidents_replay(p_account, p_actor, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION 'reason_required' USING ERRCODE = '22023';
  END IF;
  IF (CASE WHEN jsonb_typeof(p_evidence) = 'array' THEN jsonb_array_length(p_evidence) = 0 ELSE TRUE END) THEN
    RAISE EXCEPTION 'evidence_required' USING ERRCODE = '22023';
  END IF;

  -- Same lock order as creation: cause first, then the row. The cause columns are immutable, so the unlocked read is safe.
  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = p_incident AND x.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  PERFORM public.logistics_incidents_cause_lock(p_account, i.type_code, i.subject_kind, i.subject_id, i.cause_key);
  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = p_incident AND x.account_id = p_account FOR UPDATE;
  IF p_expected_version IS DISTINCT FROM i.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale_version', 'row_version', i.row_version);
  END IF;
  IF i.status <> 'resolved' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_resolved', 'row_version', i.row_version);
  END IF;
  SELECT x.id INTO v_other FROM public.logistics_incidents x
   WHERE x.account_id = p_account AND x.type_code = i.type_code AND x.subject_kind = i.subject_kind AND x.subject_id = i.subject_id
     AND x.cause_key = i.cause_key AND x.status <> 'resolved';
  IF v_other IS NOT NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'active_duplicate', 'incident_id', v_other, 'row_version', i.row_version);
  END IF;

  v_detail := jsonb_build_object('previous_resolution', i.resolution, 'previous_resolved_at', i.resolved_at,
                                 'previous_resolved_by', i.resolved_by, 'previous_assignee_user_id', i.assignee_user_id);
  UPDATE public.logistics_incidents
     SET status = 'detected', assignee_user_id = NULL, assignee_name = NULL, action = NULL, resolution = NULL, started_at = NULL,
         resolved_at = NULL, resolved_by = NULL, resolved_by_name = NULL, reopen_count = reopen_count + 1, updated_at = p_now,
         row_version = row_version + 1
   WHERE id = i.id
  RETURNING * INTO i;
  PERFORM public.logistics_incidents_record(p_account, i.id, i.row_version, 'reopened', 'resolved', i.status, p_actor, a.actor_name, a.actor_role,
    v_reason, v_detail, p_evidence, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
END; $$;
ALTER FUNCTION public.reopen_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, JSONB, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.reopen_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, JSONB, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reopen_logistics_incident(UUID, UUID, TEXT, UUID, INTEGER, TEXT, JSONB, TIMESTAMPTZ) TO service_role;

-- Adds evidence to an ACTIVE incident (a resolved one only receives evidence by being reopened). No expected version: it overwrites nothing.
CREATE OR REPLACE FUNCTION public.add_logistics_incident_evidence(
  p_account UUID, p_actor UUID, p_request_key TEXT, p_incident UUID, p_evidence JSONB, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  i public.logistics_incidents%ROWTYPE;
  v_hash TEXT;
  v_replay JSONB;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  v_hash := md5(jsonb_build_array('evidence', p_incident, p_evidence)::text);
  v_replay := public.logistics_incidents_replay(p_account, p_actor, p_request_key, v_hash);
  IF v_replay IS NOT NULL THEN
    RETURN v_replay;
  END IF;
  IF (CASE WHEN jsonb_typeof(p_evidence) = 'array' THEN jsonb_array_length(p_evidence) = 0 ELSE TRUE END) THEN
    RAISE EXCEPTION 'evidence_required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO i FROM public.logistics_incidents x WHERE x.id = p_incident AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF i.status = 'resolved' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'resolved', 'row_version', i.row_version);
  END IF;

  UPDATE public.logistics_incidents SET updated_at = p_now, row_version = row_version + 1 WHERE id = i.id
  RETURNING * INTO i;
  PERFORM public.logistics_incidents_record(p_account, i.id, i.row_version, 'evidence_added', i.status, i.status, p_actor, a.actor_name, a.actor_role,
    NULL, '{}'::jsonb, p_evidence, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'incident_id', i.id, 'status', i.status, 'row_version', i.row_version);
END; $$;
ALTER FUNCTION public.add_logistics_incident_evidence(UUID, UUID, TEXT, UUID, JSONB, TIMESTAMPTZ) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.add_logistics_incident_evidence(UUID, UUID, TEXT, UUID, JSONB, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.add_logistics_incident_evidence(UUID, UUID, TEXT, UUID, JSONB, TIMESTAMPTZ) TO service_role;
