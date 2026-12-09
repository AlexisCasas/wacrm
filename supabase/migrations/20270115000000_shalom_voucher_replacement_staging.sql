-- SHALOM-VR-02: stage correction vouchers without changing the live voucher,
-- logistics stage, tracking, template dispatches, payments or messages.
-- Safe by default: requires the existing logistics flag PLUS a new per-account
-- opt-in (FALSE by default) and a server-only environmental write gate.
ALTER TABLE public.order_logistics_settings
  ADD COLUMN IF NOT EXISTS shalom_voucher_replacement_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS public.order_voucher_replacement_candidates (
  id uuid PRIMARY KEY,
  account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  order_id uuid NOT NULL,
  replaces_document_id uuid NOT NULL REFERENCES public.order_documents(id),
  reason text NOT NULL CHECK (reason IN ('not_found', 'wrong_destination', 'customer_change', 'other')),
  status text NOT NULL DEFAULT 'pending_review' CHECK (status IN ('pending_review', 'approved', 'rejected', 'withdrawn')),
  request_key text NOT NULL CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  storage_bucket text NOT NULL DEFAULT 'order-docs' CHECK (storage_bucket = 'order-docs'),
  storage_path text NOT NULL CHECK (char_length(storage_path) <= 600),
  original_filename text NOT NULL CHECK (char_length(original_filename) BETWEEN 1 AND 200),
  mime_type text NOT NULL CHECK (mime_type IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')),
  size_bytes bigint NOT NULL CHECK (size_bytes BETWEEN 1 AND 8388608),
  content_hash text NOT NULL CHECK (content_hash ~ '^[0-9a-f]{64}$'),
  created_by uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT order_voucher_replacements_same_account
    FOREIGN KEY (order_id, account_id) REFERENCES public.order_confirmations(id, account_id) ON DELETE CASCADE,
  CONSTRAINT order_voucher_replacements_request_key UNIQUE (account_id, request_key)
);
CREATE UNIQUE INDEX IF NOT EXISTS order_voucher_replacement_one_open
  ON public.order_voucher_replacement_candidates (order_id) WHERE status = 'pending_review';
CREATE INDEX IF NOT EXISTS order_voucher_replacement_recent
  ON public.order_voucher_replacement_candidates (account_id, order_id, created_at DESC);

ALTER TABLE public.order_voucher_replacement_candidates ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_voucher_replacement_candidates FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.order_voucher_replacement_candidates TO authenticated;
GRANT ALL ON public.order_voucher_replacement_candidates TO service_role;
DROP POLICY IF EXISTS order_voucher_replacement_select ON public.order_voucher_replacement_candidates;
CREATE POLICY order_voucher_replacement_select ON public.order_voucher_replacement_candidates
  FOR SELECT USING (public.order_logistics_access(account_id));

-- A narrow, independently gated RPC. Only a candidate record is inserted.
-- In particular this NEVER updates order_documents or order_logistics.
CREATE OR REPLACE FUNCTION public.stage_shalom_voucher_replacement(
  p_account uuid, p_actor uuid, p_order uuid, p_candidate_id uuid, p_request_key text,
  p_reason text, p_storage_path text, p_filename text, p_mime text,
  p_size bigint, p_hash text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public
AS $$
DECLARE
  v_actor_name text := public.order_logistics_actor(p_account, p_actor);
  v_role public.operational_role_enum;
  v_status text;
  v_current uuid;
  v_current_hash text;
  v_shipment record;
  v_existing public.order_voucher_replacement_candidates%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_logistics_lock(p_order);

  IF NOT COALESCE((SELECT shalom_voucher_replacement_enabled
                    FROM public.order_logistics_settings WHERE account_id = p_account), false) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'feature_disabled');
  END IF;
  IF p_candidate_id IS NULL OR p_reason NOT IN ('not_found', 'wrong_destination', 'customer_change', 'other')
     OR p_reason IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$'
     OR p_mime IS NULL OR p_mime NOT IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')
     OR p_size IS NULL OR p_size < 1 OR p_size > 8388608
     OR p_hash IS NULL OR p_hash !~ '^[0-9a-f]{64}$'
     OR p_filename IS NULL OR p_filename !~ '^[A-Za-z0-9_.-]{1,200}$'
     OR p_storage_path IS DISTINCT FROM format('account-%s/orders/%s/vouchers/%s/%s',
                                                 p_account, p_order, p_candidate_id, p_filename) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_candidate');
  END IF;

  -- A retry of the same intent is idempotent, and never creates a second row.
  SELECT * INTO v_existing FROM public.order_voucher_replacement_candidates
   WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.order_id IS DISTINCT FROM p_order OR v_existing.reason IS DISTINCT FROM p_reason
       OR v_existing.content_hash IS DISTINCT FROM p_hash THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'request_key_conflict');
    END IF;
    RETURN jsonb_build_object('ok', true, 'created', false, 'candidate_id', v_existing.id);
  END IF;

  IF COALESCE((SELECT tracking_mode FROM public.order_tracking_modes
                WHERE account_id = p_account AND order_id = p_order), 'shalom') <> 'shalom' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'not_shalom');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations WHERE account_id = p_account AND order_id = p_order) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'cancelled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_finalizations
              WHERE account_id = p_account AND order_id = p_order AND cleared_at IS NULL) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'finalized');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries WHERE account_id = p_account AND order_id = p_order) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manually_delivered');
  END IF;

  SELECT status, voucher_document_id INTO v_status, v_current
    FROM public.order_logistics WHERE order_id = p_order AND account_id = p_account;
  IF v_status IS NULL OR v_status NOT IN ('voucher_validated', 'packing', 'ready_for_dispatch')
     OR v_current IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'unsupported_state');
  END IF;
  SELECT content_hash INTO v_current_hash FROM public.order_documents
   WHERE id = v_current AND account_id = p_account AND order_id = p_order
     AND kind = 'voucher' AND status = 'validated';
  IF v_current_hash IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'no_current_voucher');
  END IF;
  IF v_current_hash = p_hash THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'same_as_current');
  END IF;

  SELECT operational_role INTO v_role FROM public.profiles
    WHERE account_id = p_account AND user_id = p_actor;
  IF v_status = 'ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'supervisor_required');
  END IF;
  SELECT tracking_state, logistic_status INTO v_shipment FROM public.order_shipments
    WHERE account_id = p_account AND order_id = p_order;
  IF v_shipment.tracking_state IN ('stopped', 'delivered')
     OR v_shipment.logistic_status IN ('delivered', 'in_transit', 'at_destination')
     OR (v_shipment.tracking_state IS NOT NULL AND v_shipment.tracking_state NOT IN ('active', 'requires_attention')) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'tracking_closed');
  END IF;

  IF EXISTS (SELECT 1 FROM public.order_template_dispatches
              WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed', 'sending', 'uncertain'))
     OR EXISTS (SELECT 1 FROM public.order_customer_template_dispatches
              WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed', 'sending', 'uncertain'))
     OR EXISTS (SELECT 1 FROM public.order_shipment_voucher_messages
              WHERE account_id = p_account AND order_id = p_order AND status IN ('claimed', 'sending', 'uncertain')) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'message_in_flight');
  END IF;

  IF EXISTS (SELECT 1 FROM public.order_voucher_replacement_candidates
              WHERE order_id = p_order AND status = 'pending_review') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'pending_exists');
  END IF;

  INSERT INTO public.order_voucher_replacement_candidates
    (id, account_id, order_id, replaces_document_id, reason, request_key,
     storage_path, original_filename, mime_type, size_bytes, content_hash, created_by)
  VALUES (p_candidate_id, p_account, p_order, v_current, p_reason, p_request_key,
          p_storage_path, p_filename, p_mime, p_size, p_hash, p_actor);
  RETURN jsonb_build_object('ok', true, 'created', true, 'candidate_id', p_candidate_id);
END;
$$;
ALTER FUNCTION public.stage_shalom_voucher_replacement(uuid, uuid, uuid, uuid, text, text, text, text, text, bigint, text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.stage_shalom_voucher_replacement(uuid, uuid, uuid, uuid, text, text, text, text, text, bigint, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.stage_shalom_voucher_replacement(uuid, uuid, uuid, uuid, text, text, text, text, text, bigint, text)
  TO service_role;
