-- ============================================================
-- 20270221000000_shalom_packaging_notice
--
-- "Embalaje": an OPTIONAL photo of the parcel, sent to the customer by WhatsApp as a plain image (no template, no text), for NEW Shalom orders. It is a side record of the order:
--   * it never writes order_logistics, order_documents, order_template_dispatches or order_logistics_events, so it cannot move a status or a bar;
--   * OFF for every account (packaging_notice_enabled = FALSE). Applying this migration changes no order and no screen;
--   * forward only: an order is in scope only when order_confirmations.created_at >= packaging_notice_from, the instant of the FIRST activation,
--     stamped by the database and immutable afterwards. Pausing (enabled = FALSE) does not move it: orders created during a pause are in scope
--     again when the account resumes.
--
-- Ledger states: claimed -> sending -> accepted | failed | uncertain; accepted -> undelivered (only when Meta later reported `failed`).
-- ONE row per attempt. At most one row per order is claimed / sending / uncertain / accepted (partial unique index).
-- ============================================================

-- 1. Switch and cut-off of the account ------------------------------------------------------------------------------------------------
ALTER TABLE public.order_logistics_settings ADD COLUMN IF NOT EXISTS packaging_notice_enabled BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.order_logistics_settings ADD COLUMN IF NOT EXISTS packaging_notice_from TIMESTAMPTZ;

COMMENT ON COLUMN public.order_logistics_settings.packaging_notice_from IS
  'Cut-off of the optional packaging photo: stamped by the database at the first activation, never changed. Orders created before it are never in scope.';

-- The cut-off is decided by the database, once. Whatever a writer supplies for it is ignored on the first activation and refused afterwards.
CREATE OR REPLACE FUNCTION public.packaging_notice_freeze_cutoff()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND OLD.packaging_notice_from IS NOT NULL THEN
    IF NEW.packaging_notice_from IS DISTINCT FROM OLD.packaging_notice_from THEN
      RAISE EXCEPTION 'packaging_notice_from is immutable' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;
  NEW.packaging_notice_from := CASE WHEN NEW.packaging_notice_enabled THEN clock_timestamp() ELSE NULL END;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.packaging_notice_freeze_cutoff() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.packaging_notice_freeze_cutoff() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS packaging_notice_freeze_cutoff ON public.order_logistics_settings;
CREATE TRIGGER packaging_notice_freeze_cutoff BEFORE INSERT OR UPDATE ON public.order_logistics_settings
  FOR EACH ROW EXECUTE FUNCTION public.packaging_notice_freeze_cutoff();

-- 2. Tables --------------------------------------------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.order_packaging_photos (
  id               UUID PRIMARY KEY,
  account_id       UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id         UUID NOT NULL,
  status           TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'superseded')),
  request_key      TEXT NOT NULL CHECK (btrim(request_key) <> '' AND char_length(request_key) <= 100),
  storage_path     TEXT NOT NULL CHECK (char_length(storage_path) <= 600),
  mime_type        TEXT NOT NULL CHECK (mime_type IN ('image/jpeg', 'image/png')),
  size_bytes       BIGINT NOT NULL CHECK (size_bytes > 0 AND size_bytes <= 5242880),
  content_hash     TEXT NOT NULL CHECK (content_hash ~ '^[0-9a-f]{64}$'),
  uploaded_by      UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  uploaded_by_name TEXT NOT NULL,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT order_packaging_photos_order_fk FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations(id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_packaging_photos_path CHECK (starts_with(storage_path, 'account-' || account_id::text || '/')),
  CONSTRAINT order_packaging_photos_request_key UNIQUE (account_id, request_key)
);
CREATE UNIQUE INDEX IF NOT EXISTS order_packaging_photos_one_active ON public.order_packaging_photos (order_id) WHERE status = 'active';

CREATE TABLE IF NOT EXISTS public.order_packaging_notices (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id        UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id          UUID NOT NULL,
  request_key       TEXT NOT NULL CHECK (btrim(request_key) <> '' AND char_length(request_key) <= 100),
  attempt           INTEGER NOT NULL CHECK (attempt >= 1),
  status            TEXT NOT NULL CHECK (status IN ('claimed', 'sending', 'accepted', 'failed', 'uncertain', 'undelivered')),
  photo_id          UUID NOT NULL REFERENCES public.order_packaging_photos(id) ON DELETE CASCADE,
  conversation_id   UUID NOT NULL,
  error_code        TEXT CHECK (error_code IS NULL OR error_code ~ '^[a-z0-9_]{1,40}$'),
  message_row_id    UUID,
  wamid             TEXT,
  actor_user_id     UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  actor_name        TEXT NOT NULL,
  claimed_at        TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  sending_at        TIMESTAMPTZ,
  finished_at       TIMESTAMPTZ,
  resolution        TEXT CHECK (resolution IS NULL OR resolution IN ('confirmed_sent', 'confirmed_not_sent')),
  resolved_by       UUID REFERENCES auth.users(id) ON DELETE SET NULL,
  resolved_by_name  TEXT,
  resolved_at       TIMESTAMPTZ,
  CONSTRAINT order_packaging_notices_order_fk FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations(id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_packaging_notices_request_key UNIQUE (order_id, request_key),
  CONSTRAINT order_packaging_notices_attempt UNIQUE (order_id, attempt)
);
CREATE UNIQUE INDEX IF NOT EXISTS order_packaging_notices_one_live ON public.order_packaging_notices (order_id)
  WHERE status IN ('claimed', 'sending', 'uncertain', 'accepted');

-- Server only: the browser never reads or writes these tables; the backend reads them and writes through the functions below.
ALTER TABLE public.order_packaging_photos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_packaging_notices ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_packaging_photos, public.order_packaging_notices FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.order_packaging_photos, public.order_packaging_notices TO service_role;

-- Meta can report `failed` BEFORE the sent message is saved. The status update then matches no row and the webhook event is done, so the fact is
-- kept here by wamid and reconciled whenever the attempt is read, in whatever order the two writes happened.
CREATE TABLE IF NOT EXISTS public.order_packaging_delivery_failures (
  account_id  UUID NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  wamid       TEXT NOT NULL CHECK (btrim(wamid) <> '' AND char_length(wamid) <= 300),
  meta_code   INTEGER,
  reported_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  PRIMARY KEY (account_id, wamid)
);
ALTER TABLE public.order_packaging_delivery_failures ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_packaging_delivery_failures FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.order_packaging_delivery_failures TO service_role;

-- Called by the webhook for every `failed` status. Stores nothing for an account that never activated the feature.
CREATE OR REPLACE FUNCTION public.record_packaging_delivery_failure(p_account UUID, p_wamid TEXT, p_code INTEGER DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF p_wamid IS NULL OR btrim(p_wamid) = '' OR char_length(p_wamid) > 300
     OR NOT EXISTS (SELECT 1 FROM public.order_logistics_settings s WHERE s.account_id = p_account AND s.packaging_notice_from IS NOT NULL) THEN
    RETURN jsonb_build_object('ok', TRUE, 'stored', FALSE);
  END IF;
  INSERT INTO public.order_packaging_delivery_failures AS f (account_id, wamid, meta_code) VALUES (p_account, p_wamid, p_code)
    ON CONFLICT (account_id, wamid) DO UPDATE SET meta_code = COALESCE(f.meta_code, EXCLUDED.meta_code);
  RETURN jsonb_build_object('ok', TRUE, 'stored', TRUE);
END;
$$;
ALTER FUNCTION public.record_packaging_delivery_failure(UUID, TEXT, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_packaging_delivery_failure(UUID, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_packaging_delivery_failure(UUID, TEXT, INTEGER) TO service_role;

-- 3. Rules ---------------------------------------------------------------------------------------------------------------------------------------
-- NULL = the order belongs to the feature (forward of the cut-off, Shalom, simplified flow). Independent of the pause switch, cancellation and voucher.
CREATE OR REPLACE FUNCTION public.packaging_notice_scope(p_account UUID, p_order UUID)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s public.order_logistics_settings%ROWTYPE;
  o public.order_confirmations%ROWTYPE;
  l public.order_logistics%ROWTYPE;
BEGIN
  SELECT * INTO s FROM public.order_logistics_settings x WHERE x.account_id = p_account;
  IF NOT FOUND OR s.packaging_notice_from IS NULL THEN RETURN 'not_activated'; END IF;
  SELECT * INTO o FROM public.order_confirmations x WHERE x.id = p_order AND x.account_id = p_account;
  IF NOT FOUND OR o.created_at < s.packaging_notice_from THEN RETURN 'before_cutoff'; END IF;
  IF lower(btrim(o.agency)) <> 'shalom'
     OR COALESCE((SELECT t.tracking_mode FROM public.order_tracking_modes t WHERE t.account_id = p_account AND t.order_id = p_order), 'shalom') <> 'shalom' THEN
    RETURN 'not_shalom';
  END IF;
  -- The simplified (three bars) flow, decided exactly as order_logistics_guard decides it when there is no logistics row yet.
  SELECT * INTO l FROM public.order_logistics x WHERE x.order_id = p_order AND x.account_id = p_account;
  IF FOUND THEN
    IF l.packaging_mode <> 'voucher_direct' OR l.packaging_started_at IS NOT NULL THEN RETURN 'not_simplified'; END IF;
  ELSIF s.shalom_voucher_direct_from IS NULL OR o.created_at < s.shalom_voucher_direct_from THEN
    RETURN 'not_simplified';
  END IF;
  RETURN NULL;
END;
$$;

-- NULL = a photo may be uploaded / sent now. A draft, rejected, superseded or discarded voucher never enables it.
CREATE OR REPLACE FUNCTION public.packaging_notice_refusal(p_account UUID, p_order UUID)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_scope TEXT := public.packaging_notice_scope(p_account, p_order);
BEGIN
  IF v_scope IS NOT NULL THEN RETURN v_scope; END IF;
  IF NOT COALESCE((SELECT x.packaging_notice_enabled FROM public.order_logistics_settings x WHERE x.account_id = p_account), FALSE) THEN
    RETURN 'feature_paused';
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id = p_account AND c.order_id = p_order) THEN RETURN 'order_cancelled'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.order_documents d WHERE d.account_id = p_account AND d.order_id = p_order AND d.kind = 'voucher'
                    AND d.status IN ('pending_review', 'validated')) THEN
    RETURN 'voucher_required';
  END IF;
  RETURN NULL;
END;
$$;

-- What the screen needs to know. The actor is validated exactly like every other logistics operation.
-- WhatsApp only takes a free image while the customer wrote in the last 24 hours. Five minutes of margin, as the manual receipt already does.
CREATE OR REPLACE FUNCTION public.packaging_notice_window_open(p_account UUID, p_order UUID)
RETURNS BOOLEAN
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.order_confirmations o
      JOIN public.conversations c ON c.id = o.conversation_id AND c.account_id = o.account_id
      JOIN public.messages m ON m.conversation_id = c.id
     WHERE o.id = p_order AND o.account_id = p_account AND m.sender_type = 'customer'
       AND m.created_at > clock_timestamp() - interval '23 hours 55 minutes'
  )
$$;

CREATE OR REPLACE FUNCTION public.packaging_notice_state(p_account UUID, p_actor UUID, p_order UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  RETURN jsonb_build_object('scope', public.packaging_notice_scope(p_account, p_order), 'refusal', public.packaging_notice_refusal(p_account, p_order),
    'window_open', public.packaging_notice_window_open(p_account, p_order));
END;
$$;

-- Internal: under the order locks, settle abandoned attempts and the ones Meta later reported as not delivered. Returns the attempt that still blocks.
CREATE OR REPLACE FUNCTION public.packaging_notice_live(p_account UUID, p_order UUID)
RETURNS public.order_packaging_notices
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n public.order_packaging_notices%ROWTYPE;
BEGIN
  -- claimed and never sent (the process died before the Meta call): nothing left, safe to close.
  UPDATE public.order_packaging_notices SET status = 'failed', error_code = 'claim_expired', finished_at = clock_timestamp()
   WHERE order_id = p_order AND account_id = p_account AND status = 'claimed' AND claimed_at < clock_timestamp() - interval '5 minutes';
  -- started and never reported: it may have reached the customer. Never re-sent without a person.
  UPDATE public.order_packaging_notices SET status = 'uncertain', error_code = 'send_interrupted', finished_at = clock_timestamp()
   WHERE order_id = p_order AND account_id = p_account AND status = 'sending' AND sending_at < clock_timestamp() - interval '5 minutes';
  -- accepted by Meta and later reported as failed: it was not delivered, a new attempt is allowed. `sent` (pending) keeps blocking.
  -- A failure that arrived before the message was saved: give the chat message the status the webhook could not apply.
  UPDATE public.messages msg SET status = 'failed'
    FROM public.order_packaging_notices x, public.order_packaging_delivery_failures f, public.conversations c
   WHERE x.order_id = p_order AND x.account_id = p_account AND x.status = 'accepted'
     AND f.account_id = p_account AND f.wamid = x.wamid
     AND msg.id = x.message_row_id AND msg.message_id = x.wamid AND c.id = msg.conversation_id AND c.account_id = p_account
     AND public.whatsapp_status_can_advance(msg.status, 'failed');
  UPDATE public.order_packaging_notices x SET status = 'undelivered', error_code = CASE WHEN EXISTS (
       SELECT 1 FROM public.order_packaging_delivery_failures w WHERE w.account_id = p_account AND w.wamid = x.wamid AND w.meta_code = 131047
     ) THEN 'window_closed' ELSE 'meta_delivery_failed' END
   WHERE x.order_id = p_order AND x.account_id = p_account AND x.status = 'accepted'
     AND (EXISTS (SELECT 1 FROM public.messages m JOIN public.conversations c ON c.id = m.conversation_id
                   WHERE m.id = x.message_row_id AND c.account_id = p_account AND m.status = 'failed')
          OR EXISTS (SELECT 1 FROM public.order_packaging_delivery_failures f WHERE f.account_id = p_account AND f.wamid = x.wamid));
  SELECT * INTO n FROM public.order_packaging_notices x
   WHERE x.order_id = p_order AND x.account_id = p_account AND x.status IN ('claimed', 'sending', 'uncertain', 'accepted');
  RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION public.packaging_notice_blocker(p_status TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS $$
  SELECT CASE p_status WHEN 'accepted' THEN 'already_sent' WHEN 'uncertain' THEN 'uncertain' ELSE 'in_progress' END
$$;

CREATE OR REPLACE FUNCTION public.register_packaging_photo(
  p_account UUID, p_actor UUID, p_order UUID, p_id UUID, p_request_key TEXT, p_storage_path TEXT, p_mime TEXT, p_size BIGINT, p_hash TEXT
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  v_refusal TEXT;
  n public.order_packaging_notices%ROWTYPE;
  f public.order_packaging_photos%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_logistics_lock(p_order);

  SELECT * INTO f FROM public.order_packaging_photos x WHERE x.account_id = p_account AND x.request_key = p_request_key;
  IF FOUND THEN
    IF f.order_id <> p_order OR f.content_hash <> p_hash THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'request_key_conflict'); END IF;
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'photo_id', f.id);
  END IF;

  v_refusal := public.packaging_notice_refusal(p_account, p_order);
  IF v_refusal IS NOT NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', v_refusal); END IF;
  n := public.packaging_notice_live(p_account, p_order);
  IF n.id IS NOT NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', public.packaging_notice_blocker(n.status)); END IF;

  SELECT * INTO f FROM public.order_packaging_photos x WHERE x.order_id = p_order AND x.status = 'active';
  IF FOUND AND f.content_hash = p_hash THEN RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'photo_id', f.id); END IF;
  UPDATE public.order_packaging_photos SET status = 'superseded' WHERE order_id = p_order AND status = 'active';
  INSERT INTO public.order_packaging_photos (id, account_id, order_id, request_key, storage_path, mime_type, size_bytes, content_hash, uploaded_by, uploaded_by_name)
  VALUES (p_id, p_account, p_order, p_request_key, p_storage_path, p_mime, p_size, p_hash, p_actor, v_name);
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'photo_id', p_id);
END;
$$;

CREATE OR REPLACE FUNCTION public.begin_packaging_notice(
  p_account UUID, p_actor UUID, p_order UUID, p_request_key TEXT
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  v_refusal TEXT;
  v_conversation UUID;
  n public.order_packaging_notices%ROWTYPE;
  d public.order_packaging_notices%ROWTYPE;
  f public.order_packaging_photos%ROWTYPE;
BEGIN
  IF p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_logistics_lock(p_order);
  n := public.packaging_notice_live(p_account, p_order);

  -- The same operation again (double click, HTTP retry): answer what happened, never send twice.
  SELECT * INTO d FROM public.order_packaging_notices x WHERE x.order_id = p_order AND x.request_key = p_request_key;
  IF FOUND THEN
    IF d.status = 'accepted' THEN RETURN jsonb_build_object('ok', TRUE, 'replay', TRUE, 'notice_id', d.id); END IF;
    RETURN jsonb_build_object('ok', FALSE, 'notice_id', d.id, 'reason',
      CASE WHEN d.status IN ('failed', 'undelivered') THEN 'attempt_closed' ELSE public.packaging_notice_blocker(d.status) END);
  END IF;

  v_refusal := public.packaging_notice_refusal(p_account, p_order);
  IF v_refusal IS NOT NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', v_refusal); END IF;
  IF n.id IS NOT NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', public.packaging_notice_blocker(n.status), 'notice_id', n.id); END IF;
  SELECT * INTO f FROM public.order_packaging_photos x WHERE x.order_id = p_order AND x.account_id = p_account AND x.status = 'active';
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'photo_required'); END IF;
  SELECT c.conversation_id INTO v_conversation FROM public.order_confirmations c WHERE c.id = p_order AND c.account_id = p_account;
  IF v_conversation IS NULL THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_without_conversation'); END IF;

  IF NOT public.packaging_notice_window_open(p_account, p_order) THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'window_closed'); END IF;

  INSERT INTO public.order_packaging_notices
    (account_id, order_id, request_key, attempt, status, photo_id, conversation_id, actor_user_id, actor_name)
  VALUES
    (p_account, p_order, p_request_key, 1 + COALESCE((SELECT max(x.attempt) FROM public.order_packaging_notices x WHERE x.order_id = p_order), 0),
     'claimed', f.id, v_conversation, p_actor, v_name)
  RETURNING * INTO d;
  RETURN jsonb_build_object('ok', TRUE, 'replay', FALSE, 'notice_id', d.id, 'conversation_id', v_conversation, 'storage_path', f.storage_path, 'photo_id', f.id);
END;
$$;

-- claimed -> sending, right before the Meta call, with every rule checked AGAIN (voucher rejected, cancellation, agency change, pause).
CREATE OR REPLACE FUNCTION public.mark_packaging_notice_sending(p_account UUID, p_actor UUID, p_notice UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n public.order_packaging_notices%ROWTYPE;
  v_refusal TEXT;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  SELECT * INTO n FROM public.order_packaging_notices x WHERE x.id = p_notice AND x.account_id = p_account;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  PERFORM public.order_payments_lock(n.order_id);
  PERFORM public.order_logistics_lock(n.order_id);
  SELECT * INTO n FROM public.order_packaging_notices x WHERE x.id = p_notice FOR UPDATE;
  IF n.status <> 'claimed' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'in_progress'); END IF;
  v_refusal := public.packaging_notice_refusal(p_account, n.order_id);
  IF v_refusal IS NULL AND NOT public.packaging_notice_window_open(p_account, n.order_id) THEN v_refusal := 'window_closed'; END IF;
  IF v_refusal IS NOT NULL THEN
    UPDATE public.order_packaging_notices SET status = 'failed', error_code = v_refusal, finished_at = clock_timestamp() WHERE id = p_notice;
    RETURN jsonb_build_object('ok', FALSE, 'reason', v_refusal);
  END IF;
  UPDATE public.order_packaging_notices SET status = 'sending', sending_at = clock_timestamp() WHERE id = p_notice;
  RETURN jsonb_build_object('ok', TRUE);
END;
$$;

CREATE OR REPLACE FUNCTION public.finish_packaging_notice(
  p_account UUID, p_actor UUID, p_notice UUID, p_outcome TEXT, p_message_row_id UUID DEFAULT NULL, p_wamid TEXT DEFAULT NULL, p_error_code TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  n public.order_packaging_notices%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  IF p_outcome IS NULL OR p_outcome NOT IN ('accepted', 'failed', 'uncertain') THEN RAISE EXCEPTION 'invalid_outcome' USING ERRCODE = '22023'; END IF;
  IF p_outcome = 'accepted' AND (p_wamid IS NULL OR btrim(p_wamid) = '') THEN RAISE EXCEPTION 'wamid_required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO n FROM public.order_packaging_notices x WHERE x.id = p_notice AND x.account_id = p_account;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  PERFORM public.order_logistics_lock(n.order_id);
  SELECT * INTO n FROM public.order_packaging_notices x WHERE x.id = p_notice FOR UPDATE;
  IF n.status = p_outcome THEN RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE); END IF;
  -- only an attempt that was really started can be accepted or be uncertain
  IF NOT (n.status = 'sending' OR (n.status = 'claimed' AND p_outcome = 'failed')) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_state');
  END IF;
  UPDATE public.order_packaging_notices
     SET status = p_outcome, finished_at = clock_timestamp(), message_row_id = p_message_row_id, wamid = p_wamid,
         error_code = CASE WHEN p_outcome = 'accepted' THEN NULL ELSE p_error_code END
   WHERE id = p_notice;
  -- Meta may already have reported this wamid as failed: settle it now.
  IF p_outcome = 'accepted' THEN PERFORM public.packaging_notice_live(p_account, n.order_id); END IF;
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE);
END;
$$;

-- A person settles an uncertain attempt after looking at the chat. It records a fact, so it works while paused or cancelled; it never sends.
CREATE OR REPLACE FUNCTION public.resolve_packaging_notice(p_account UUID, p_actor UUID, p_order UUID, p_notice UUID, p_resolution TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  n public.order_packaging_notices%ROWTYPE;
BEGIN
  IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent', 'confirmed_not_sent') THEN
    RAISE EXCEPTION 'invalid_resolution' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);
  PERFORM public.packaging_notice_live(p_account, p_order);
  SELECT * INTO n FROM public.order_packaging_notices x WHERE x.id = p_notice AND x.account_id = p_account AND x.order_id = p_order FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_found'); END IF;
  IF n.resolution = p_resolution THEN RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE); END IF;
  IF n.status <> 'uncertain' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_uncertain'); END IF;
  UPDATE public.order_packaging_notices
     SET status = CASE WHEN p_resolution = 'confirmed_sent' THEN 'accepted' ELSE 'failed' END,
         resolution = p_resolution, resolved_by = p_actor, resolved_by_name = v_name, resolved_at = clock_timestamp()
   WHERE id = p_notice;
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE);
END;
$$;

DO $$
DECLARE f TEXT;
BEGIN
  FOREACH f IN ARRAY ARRAY[
    'packaging_notice_scope(uuid,uuid)', 'packaging_notice_refusal(uuid,uuid)', 'packaging_notice_live(uuid,uuid)', 'packaging_notice_blocker(text)',
    'packaging_notice_window_open(uuid,uuid)'
  ] LOOP
    EXECUTE format('ALTER FUNCTION public.%s OWNER TO postgres', f);
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon, authenticated, service_role', f);
  END LOOP;
  FOREACH f IN ARRAY ARRAY[
    'packaging_notice_state(uuid,uuid,uuid)', 'register_packaging_photo(uuid,uuid,uuid,uuid,text,text,text,bigint,text)',
    'begin_packaging_notice(uuid,uuid,uuid,text)', 'mark_packaging_notice_sending(uuid,uuid,uuid)',
    'finish_packaging_notice(uuid,uuid,uuid,text,uuid,text,text)', 'resolve_packaging_notice(uuid,uuid,uuid,uuid,text)'
  ] LOOP
    EXECUTE format('ALTER FUNCTION public.%s OWNER TO postgres', f);
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon, authenticated', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO service_role', f);
  END LOOP;
END $$;
