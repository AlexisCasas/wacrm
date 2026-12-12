-- ============================================================
-- 20261219000000_order_voucher_drafts
--
-- VOUCHER-DRAFTS-01 · a voucher can be SAVED AS A DRAFT, reviewed, then sent to review (the existing `pending_review` state and the existing review
-- RPC) or deleted while it is still a draft.
--
-- ADDITIVE and local to PR-04's own objects. It does NOT redefine register_order_document, review_order_document, begin_document_ocr,
-- associate_order_document or start_order_packaging: every one of them already refuses (`frozen`) a voucher whose status is not `pending_review`,
-- so a `draft` can be neither reviewed, validated, rejected, OCR'd nor associated, and it never touches order_logistics or any payment.
--
--   * document status: + `draft` (saved, not sent) and + `discarded` (logical deletion of a draft; terminal, row kept for the audit trail).
--   * guard trigger: a draft may only become `pending_review` or `discarded` (nothing else changes); `discarded` is frozen like `rejected`.
--   * order_logistics_events: + (rebuilt from the CURRENT vocabulary, never a hard-coded list) voucher_draft_saved / voucher_draft_submitted / voucher_draft_discarded (append-only audit, who / when / order / document).
--   * RPCs (service_role only, same actor check as every PR-04 RPC: flag ON + logistics|supervisor + owner|admin|agent):
--       save_order_voucher_draft, submit_order_voucher_draft, discard_order_voucher_draft.
--
-- Historic rows are not modified. Rollback: docs/orders/voucher-drafts/ROLLBACK.sql.
-- ============================================================

-- 1. Status vocabulary ----------------------------------------------------------------------------------------------------------------------
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_status_check;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_status_check
  CHECK (status IN ('draft', 'pending_review', 'validated', 'rejected', 'superseded', 'active', 'discarded'));

ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_voucher_shape;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_voucher_shape CHECK (
  kind <> 'voucher' OR (source = 'upload' AND status IN ('draft', 'pending_review', 'validated', 'rejected', 'superseded', 'discarded'))
);

-- A draft / discarded voucher always belongs to an order (bulk "pending association" uploads never become drafts).
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_draft_shape;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_draft_shape CHECK (
  status NOT IN ('draft') OR (kind = 'voucher' AND order_id IS NOT NULL AND association = 'direct')
);

-- 2. Audit vocabulary ------------------------------------------------------------------------------------------------------------------------
-- The event vocabulary was extended by several later migrations (evidence upload, shipments, payments, ...) and by Phase 3 branches. A hard-coded list
-- here would silently DROP those types, so the new CHECK is rebuilt from the CURRENT definition plus the three new draft events.
DO $$
DECLARE
  v_def TEXT;
  v_types TEXT[];
  v_new TEXT[] := ARRAY['voucher_draft_saved', 'voucher_draft_submitted', 'voucher_draft_discarded'];
BEGIN
  SELECT pg_get_constraintdef(c.oid) INTO v_def FROM pg_constraint c
   WHERE c.conname = 'order_logistics_events_type_check' AND c.conrelid = 'public.order_logistics_events'::regclass;
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'order_logistics_events_type_check not found' USING ERRCODE = '55000';
  END IF;
  SELECT array_agg(DISTINCT m[1]) INTO v_types FROM regexp_matches(v_def, '''([a-z_0-9]+)''', 'g') AS m;
  IF v_types IS NULL OR NOT ('voucher_uploaded' = ANY (v_types)) THEN
    RAISE EXCEPTION 'could not read the current event vocabulary' USING ERRCODE = '55000';
  END IF;
  v_types := ARRAY(SELECT DISTINCT x FROM unnest(v_types || v_new) x);
  ALTER TABLE public.order_logistics_events DROP CONSTRAINT order_logistics_events_type_check;
  EXECUTE format('ALTER TABLE public.order_logistics_events ADD CONSTRAINT order_logistics_events_type_check CHECK (event_type IN (%s))',
                 (SELECT string_agg(quote_literal(x), ', ' ORDER BY x) FROM unnest(v_types) x));
END $$;

-- 3. Guard: same function as before + the draft / discarded rules ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.order_documents_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_order_account UUID;
  v_order_conversation UUID;
  v_msg_account UUID;
  v_msg_conversation UUID;
  v_identity TEXT[] := ARRAY['id', 'account_id', 'kind', 'request_key', 'storage_bucket', 'storage_path', 'original_filename', 'mime_type',
                             'size_bytes', 'content_hash', 'source', 'uploaded_by', 'batch_id', 'created_at'];
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.order_id IS NOT NULL THEN
      SELECT o.account_id, o.conversation_id INTO v_order_account, v_order_conversation FROM public.order_confirmations o WHERE o.id = NEW.order_id;
      IF v_order_account IS DISTINCT FROM NEW.account_id THEN
        RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
      END IF;
    END IF;
    IF NEW.source_message_id IS NOT NULL THEN
      SELECT c.account_id, c.id INTO v_msg_account, v_msg_conversation
        FROM public.messages m JOIN public.conversations c ON c.id = m.conversation_id WHERE m.id = NEW.source_message_id;
      IF v_msg_account IS DISTINCT FROM NEW.account_id OR v_msg_conversation IS DISTINCT FROM v_order_conversation THEN
        RAISE EXCEPTION 'message is not part of the order conversation' USING ERRCODE = '42501';
      END IF;
    END IF;
    RETURN NEW;
  END IF;

  -- UPDATE ------------------------------------------------------
  IF (SELECT jsonb_object_agg(k, to_jsonb(NEW) -> k) FROM unnest(v_identity) k)
     IS DISTINCT FROM (SELECT jsonb_object_agg(k, to_jsonb(OLD) -> k) FROM unnest(v_identity) k) THEN
    RAISE EXCEPTION 'document identity is immutable' USING ERRCODE = '42501';
  END IF;
  -- source_message_id may only go to NULL (the chat message was deleted), never be re-pointed.
  IF NEW.source_message_id IS DISTINCT FROM OLD.source_message_id AND NEW.source_message_id IS NOT NULL THEN
    RAISE EXCEPTION 'document identity is immutable' USING ERRCODE = '42501';
  END IF;

  IF OLD.status IN ('validated', 'rejected', 'superseded', 'active', 'discarded') THEN
    -- Frozen: only the status may move (validated|active -> superseded), plus bookkeeping. `discarded` never moves.
    IF (to_jsonb(NEW) - 'status' - 'row_version' - 'updated_at' - 'source_message_id')
       IS DISTINCT FROM (to_jsonb(OLD) - 'status' - 'row_version' - 'updated_at' - 'source_message_id') THEN
      RAISE EXCEPTION 'a validated, rejected or superseded document is frozen' USING ERRCODE = '42501';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (OLD.status IN ('validated', 'active') AND NEW.status = 'superseded') THEN
      RAISE EXCEPTION 'illegal document status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
  ELSIF OLD.status = 'draft' THEN
    -- A draft is inert: the only legal moves are "send to review" and "discard"; no other column may change while it is one.
    IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status NOT IN ('pending_review', 'discarded') THEN
      RAISE EXCEPTION 'illegal document status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
    IF (to_jsonb(NEW) - 'status' - 'row_version' - 'updated_at' - 'source_message_id')
       IS DISTINCT FROM (to_jsonb(OLD) - 'status' - 'row_version' - 'updated_at' - 'source_message_id') THEN
      RAISE EXCEPTION 'a draft voucher only moves to review or to discarded' USING ERRCODE = '42501';
    END IF;
  ELSE
    -- pending_review: free to be reviewed / re-associated, may become validated or rejected only (never back to draft).
    IF NEW.status IS DISTINCT FROM OLD.status AND NEW.status NOT IN ('validated', 'rejected') THEN
      RAISE EXCEPTION 'illegal document status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
    IF NEW.order_id IS DISTINCT FROM OLD.order_id AND NEW.order_id IS NOT NULL THEN
      SELECT o.account_id INTO v_order_account FROM public.order_confirmations o WHERE o.id = NEW.order_id;
      IF v_order_account IS DISTINCT FROM NEW.account_id THEN
        RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status OR NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.reviewed_data IS DISTINCT FROM OLD.reviewed_data THEN
    NEW.row_version := OLD.row_version + 1;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_documents_guard() OWNER TO postgres;

-- 4. save_order_voucher_draft: records an ALREADY-UPLOADED file as a draft ----------------------------------------------------------------------
-- Same contract as register_order_document (file first, then this row; idempotent on (account, request_key)) but: the order is REQUIRED, the row
-- is born `draft`, and no OCR / review / logistics state is touched. Refused while the order is in packaging (same lock as an upload) or cancelled.
CREATE OR REPLACE FUNCTION public.save_order_voucher_draft(
  p_account UUID, p_actor UUID, p_doc_id UUID, p_order UUID, p_request_key TEXT,
  p_storage_path TEXT, p_filename TEXT, p_mime TEXT, p_size BIGINT, p_hash TEXT, p_allow_duplicate BOOLEAN DEFAULT FALSE
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  v_existing public.order_documents%ROWTYPE;
  v_dup RECORD;
  v_status TEXT;
BEGIN
  IF p_doc_id IS NULL OR p_order IS NULL OR p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_existing FROM public.order_documents d WHERE d.account_id = p_account AND d.request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.content_hash IS DISTINCT FROM p_hash THEN
      RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'document_id', v_existing.id, 'order_id', v_existing.order_id,
                              'association', v_existing.association, 'status', v_existing.status);
  END IF;

  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order;
  IF v_status IN ('packing', 'ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_locked');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;

  IF NOT COALESCE(p_allow_duplicate, FALSE) THEN
    SELECT d.id, d.order_id INTO v_dup FROM public.order_documents d
     WHERE d.account_id = p_account AND d.kind = 'voucher' AND d.content_hash = p_hash AND d.status IN ('draft', 'pending_review', 'validated')
     ORDER BY d.created_at LIMIT 1;
    IF FOUND THEN
      RETURN jsonb_build_object('ok', FALSE, 'reason', 'duplicate', 'duplicate_of', v_dup.id, 'duplicate_order_id', v_dup.order_id);
    END IF;
  END IF;

  BEGIN
    INSERT INTO public.order_documents
      (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes,
       content_hash, source, uploaded_by)
    VALUES
      (p_doc_id, p_account, p_order, 'voucher', 'draft', 'direct', p_request_key, p_storage_path, p_filename, p_mime, p_size,
       p_hash, 'upload', p_actor);
  EXCEPTION WHEN unique_violation THEN
    SELECT * INTO v_existing FROM public.order_documents d WHERE d.account_id = p_account AND d.request_key = p_request_key;
    IF FOUND AND v_existing.content_hash = p_hash THEN
      RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'document_id', v_existing.id, 'order_id', v_existing.order_id,
                                'association', v_existing.association, 'status', v_existing.status);
    END IF;
    RAISE;
  END;

  PERFORM public.order_logistics_log(p_account, p_order, p_doc_id, NULL, p_actor, v_name, 'voucher_draft_saved', 'ok', NULL, NULL, NULL,
    jsonb_build_object('size_bytes', p_size, 'mime', p_mime));
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'document_id', p_doc_id, 'order_id', p_order, 'association', 'direct', 'status', 'draft');
END;
$$;
ALTER FUNCTION public.save_order_voucher_draft(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT, BOOLEAN) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.save_order_voucher_draft(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.save_order_voucher_draft(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT, BOOLEAN) TO service_role;

-- 5. submit / discard share one body: lock order -> lock document -> re-check state, order and version ---------------------------------------------
-- p_action: 'submit' (draft -> pending_review, the existing review mechanism takes over from there) | 'discard' (draft -> discarded).
-- Idempotent replays: submitting an already-submitted voucher and discarding an already-discarded one answer ok / changed=false. Anything that is
-- not a draft (in review, validated, rejected, superseded) is refused with `not_draft`: this function can never delete or move a sent voucher.
CREATE OR REPLACE FUNCTION public.order_voucher_draft_transition(
  p_account UUID, p_actor UUID, p_doc UUID, p_action TEXT, p_expected_row_version INTEGER DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account, p_actor);
  d public.order_documents%ROWTYPE;
  v_order UUID;
  v_status TEXT;
  v_target TEXT := CASE p_action WHEN 'submit' THEN 'pending_review' ELSE 'discarded' END;
  v_event TEXT := CASE p_action WHEN 'submit' THEN 'voucher_draft_submitted' ELSE 'voucher_draft_discarded' END;
BEGIN
  IF p_action IS NULL OR p_action NOT IN ('submit', 'discard') THEN
    RAISE EXCEPTION 'invalid_action' USING ERRCODE = '22023';
  END IF;

  -- Same lock order as review_order_document: order first, then the document row.
  SELECT x.order_id INTO v_order FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF v_order IS NOT NULL THEN
    PERFORM public.order_logistics_lock(v_order);
  END IF;
  SELECT * INTO d FROM public.order_documents x WHERE x.id = p_doc AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF d.kind <> 'voucher' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_a_voucher');
  END IF;

  IF d.status = v_target THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'status', d.status, 'row_version', d.row_version);
  END IF;
  IF d.status <> 'draft' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_draft', 'status', d.status);
  END IF;
  IF p_expected_row_version IS NOT NULL AND p_expected_row_version <> d.row_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale', 'row_version', d.row_version);
  END IF;

  -- Packaging started: no voucher moves any more (same rule as upload and validate). Not an exception for drafts.
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = d.order_id FOR UPDATE;
  IF v_status IN ('packing', 'ready_for_dispatch') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_locked');
  END IF;
  IF p_action = 'submit' AND EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = d.order_id AND c.account_id = p_account) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_cancelled');
  END IF;

  UPDATE public.order_documents SET status = v_target WHERE id = p_doc;
  PERFORM public.order_logistics_log(p_account, d.order_id, p_doc, NULL, p_actor, v_name, v_event, 'ok', NULL, NULL, NULL, '{}'::jsonb);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'status', v_target, 'row_version', d.row_version + 1);
END;
$$;
ALTER FUNCTION public.order_voucher_draft_transition(UUID, UUID, UUID, TEXT, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_voucher_draft_transition(UUID, UUID, UUID, TEXT, INTEGER) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.submit_order_voucher_draft(p_account UUID, p_actor UUID, p_doc UUID, p_expected_row_version INTEGER DEFAULT NULL)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT public.order_voucher_draft_transition(p_account, p_actor, p_doc, 'submit', p_expected_row_version)
$$;
ALTER FUNCTION public.submit_order_voucher_draft(UUID, UUID, UUID, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.submit_order_voucher_draft(UUID, UUID, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.submit_order_voucher_draft(UUID, UUID, UUID, INTEGER) TO service_role;

CREATE OR REPLACE FUNCTION public.discard_order_voucher_draft(p_account UUID, p_actor UUID, p_doc UUID, p_expected_row_version INTEGER DEFAULT NULL)
RETURNS JSONB LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  SELECT public.order_voucher_draft_transition(p_account, p_actor, p_doc, 'discard', p_expected_row_version)
$$;
ALTER FUNCTION public.discard_order_voucher_draft(UUID, UUID, UUID, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.discard_order_voucher_draft(UUID, UUID, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.discard_order_voucher_draft(UUID, UUID, UUID, INTEGER) TO service_role;
