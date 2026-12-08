-- ============================================================
-- 20270102000000_order_cancellation_refunds
--
-- Fase 3 · F3-03, normal cancellation (D-NR-03, confirmed 05/12/2026): record a refund that was made OUTSIDE WACRM, with its proof.
--
-- WACRM moves no money. Nothing here edits order_payments, order_financials, order_cancellations, the order, its documents or its shipment:
-- two new append-only tables describe what a person says was returned and show the evidence. A wrong record is never edited or deleted;
-- a Supervisor voids it with a reason and records a new one.
--
-- Who: only the Supervisor area records or voids (the same area that is required to cancel an order with confirmed money). Logistics may read.
-- D05 has not defined a collections role; widening this needs that decision.
--
-- Additive only. Every account is OFF by default. Late (post-voucher) cancellation approval stays out of scope (D03/D05).
-- ============================================================

CREATE TABLE public.order_cancellation_refund_settings (
  account_id UUID PRIMARY KEY REFERENCES public.accounts(id) ON DELETE CASCADE,
  recording_enabled BOOLEAN NOT NULL DEFAULT FALSE,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE public.order_cancellation_refunds (
  id UUID PRIMARY KEY,
  account_id UUID NOT NULL REFERENCES public.accounts(id),
  order_id UUID NOT NULL,
  amount NUMERIC(12,2) NOT NULL CHECK (amount > 0),
  method TEXT NOT NULL CHECK (char_length(btrim(method)) BETWEEN 1 AND 40),
  operation_number TEXT NOT NULL CHECK (char_length(btrim(operation_number)) BETWEEN 1 AND 60),
  refunded_on DATE NOT NULL,
  note TEXT NOT NULL CHECK (char_length(btrim(note)) BETWEEN 1 AND 300),
  storage_path TEXT NOT NULL UNIQUE,
  sha256 TEXT NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  mime_type TEXT NOT NULL CHECK (mime_type IN ('application/pdf', 'image/jpeg', 'image/png', 'image/webp')),
  size_bytes INTEGER NOT NULL CHECK (size_bytes BETWEEN 1 AND 8388608),
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  request_key TEXT NOT NULL CHECK (request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  payload_hash TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (account_id, request_key),
  UNIQUE (id, account_id),
  FOREIGN KEY (account_id, order_id) REFERENCES public.order_cancellations (account_id, order_id),
  CHECK (storage_path LIKE 'account-' || account_id || '/orders/' || order_id || '/refund-proofs/' || id || '/%')
);
CREATE INDEX order_cancellation_refunds_order ON public.order_cancellation_refunds (account_id, order_id, created_at);

CREATE TABLE public.order_cancellation_refund_voids (
  refund_id UUID PRIMARY KEY,
  account_id UUID NOT NULL,
  order_id UUID NOT NULL,
  reason TEXT NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 1 AND 300),
  actor_user_id UUID NOT NULL,
  actor_name TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  FOREIGN KEY (refund_id, account_id) REFERENCES public.order_cancellation_refunds (id, account_id)
);
CREATE INDEX order_cancellation_refund_voids_order ON public.order_cancellation_refund_voids (account_id, order_id);

CREATE FUNCTION public.order_cancellation_refunds_immutable() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'refund_record_immutable' USING ERRCODE = '42501';
END $$;
ALTER FUNCTION public.order_cancellation_refunds_immutable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_cancellation_refunds_immutable() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER order_cancellation_refunds_immutable BEFORE UPDATE OR DELETE ON public.order_cancellation_refunds
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();
CREATE TRIGGER order_cancellation_refund_voids_immutable BEFORE UPDATE OR DELETE ON public.order_cancellation_refund_voids
  FOR EACH ROW EXECUTE FUNCTION public.order_cancellation_refunds_immutable();

ALTER TABLE public.order_cancellation_refund_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_cancellation_refunds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.order_cancellation_refund_voids ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_cancellation_refund_settings, public.order_cancellation_refunds, public.order_cancellation_refund_voids
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON public.order_cancellation_refund_settings TO service_role;
-- Records are written only by the RPCs below (SECURITY DEFINER). service_role may read; nobody may write directly.
GRANT SELECT ON public.order_cancellation_refunds, public.order_cancellation_refund_voids TO service_role;
GRANT SELECT ON public.order_cancellation_refunds, public.order_cancellation_refund_voids TO authenticated;
CREATE POLICY order_cancellation_refunds_select ON public.order_cancellation_refunds
  FOR SELECT TO authenticated USING (public.order_payments_access(account_id));
CREATE POLICY order_cancellation_refund_voids_select ON public.order_cancellation_refund_voids
  FOR SELECT TO authenticated USING (public.order_payments_access(account_id));

-- Supervisor area, payments module on, and this account switched on.
CREATE FUNCTION public.order_cancellation_refund_actor(p_account UUID, p_actor UUID) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE a RECORD;
BEGIN
  SELECT * INTO a FROM public.order_payments_actor(p_account, p_actor);
  IF a.actor_role <> 'supervisor' THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF NOT COALESCE((SELECT s.recording_enabled FROM public.order_cancellation_refund_settings s WHERE s.account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;
  RETURN a.actor_name;
END $$;
ALTER FUNCTION public.order_cancellation_refund_actor(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_cancellation_refund_actor(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

CREATE FUNCTION public.record_order_cancellation_refund(
  p_account UUID, p_actor UUID, p_order UUID, p_request_key TEXT, p_refund UUID, p_amount NUMERIC, p_method TEXT,
  p_operation_number TEXT, p_refunded_on DATE, p_note TEXT, p_storage_path TEXT, p_sha256 TEXT, p_mime TEXT, p_size INTEGER
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name TEXT;
  c public.order_cancellations%ROWTYPE;
  v_existing public.order_cancellation_refunds%ROWTYPE;
  v_method TEXT := btrim(p_method);
  v_operation TEXT := btrim(p_operation_number);
  v_note TEXT := btrim(p_note);
  v_hash TEXT;
  v_recorded NUMERIC(12,2);
BEGIN
  v_name := public.order_cancellation_refund_actor(p_account, p_actor);
  IF p_order IS NULL OR p_refund IS NULL OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount <> round(p_amount, 2) OR p_amount > 99999999
     OR v_method IS NULL OR char_length(v_method) NOT BETWEEN 1 AND 40
     OR v_operation IS NULL OR char_length(v_operation) NOT BETWEEN 1 AND 60
     OR v_note IS NULL OR char_length(v_note) NOT BETWEEN 1 AND 300
     OR p_refunded_on IS NULL OR p_refunded_on > (now() AT TIME ZONE 'America/Lima')::date
     OR p_sha256 IS NULL OR p_storage_path IS NULL OR p_mime IS NULL OR p_size IS NULL THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  PERFORM public.order_payments_lock(p_order);
  SELECT * INTO c FROM public.order_cancellations WHERE account_id = p_account AND order_id = p_order;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'order_not_cancelled'); END IF;

  -- The file is identified by its content, so a retry with a fresh upload path is still the same request.
  v_hash := md5(jsonb_build_array(p_order, p_actor, p_amount::numeric(12,2), v_method, v_operation, p_refunded_on, v_note, p_sha256)::text);
  SELECT * INTO v_existing FROM public.order_cancellation_refunds WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_existing.payload_hash <> v_hash THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'replayed', TRUE, 'refund_id', v_existing.id);
  END IF;

  IF NOT c.refund_required THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'refund_not_required'); END IF;
  -- The same bank operation or the same proof must not be counted twice for an order while the first record stands.
  IF EXISTS (
    SELECT 1 FROM public.order_cancellation_refunds r
     WHERE r.account_id = p_account AND r.order_id = p_order
       AND (r.sha256 = p_sha256 OR (lower(r.method) = lower(v_method) AND lower(r.operation_number) = lower(v_operation)))
       AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refund_voids v WHERE v.refund_id = r.id)
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'duplicate_refund');
  END IF;
  SELECT COALESCE(SUM(r.amount), 0) INTO v_recorded FROM public.order_cancellation_refunds r
   WHERE r.account_id = p_account AND r.order_id = p_order
     AND NOT EXISTS (SELECT 1 FROM public.order_cancellation_refund_voids v WHERE v.refund_id = r.id);
  IF v_recorded + p_amount > c.paid_confirmed THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'exceeds_paid', 'remaining', c.paid_confirmed - v_recorded);
  END IF;

  INSERT INTO public.order_cancellation_refunds
    (id, account_id, order_id, amount, method, operation_number, refunded_on, note, storage_path, sha256, mime_type, size_bytes,
     actor_user_id, actor_name, request_key, payload_hash)
  VALUES (p_refund, p_account, p_order, p_amount, v_method, v_operation, p_refunded_on, v_note, p_storage_path, p_sha256, p_mime, p_size,
          p_actor, v_name, p_request_key, v_hash);
  RETURN jsonb_build_object('ok', TRUE, 'replayed', FALSE, 'refund_id', p_refund, 'remaining', c.paid_confirmed - v_recorded - p_amount);
END $$;
ALTER FUNCTION public.record_order_cancellation_refund(UUID, UUID, UUID, TEXT, UUID, NUMERIC, TEXT, TEXT, DATE, TEXT, TEXT, TEXT, TEXT, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_order_cancellation_refund(UUID, UUID, UUID, TEXT, UUID, NUMERIC, TEXT, TEXT, DATE, TEXT, TEXT, TEXT, TEXT, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_order_cancellation_refund(UUID, UUID, UUID, TEXT, UUID, NUMERIC, TEXT, TEXT, DATE, TEXT, TEXT, TEXT, TEXT, INTEGER) TO service_role;

CREATE FUNCTION public.void_order_cancellation_refund(p_account UUID, p_actor UUID, p_order UUID, p_refund UUID, p_reason TEXT)
RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_name TEXT; v_reason TEXT := btrim(p_reason);
BEGIN
  v_name := public.order_cancellation_refund_actor(p_account, p_actor);
  IF p_order IS NULL OR p_refund IS NULL OR v_reason IS NULL OR char_length(v_reason) NOT BETWEEN 1 AND 300 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_payments_lock(p_order);
  IF NOT EXISTS (SELECT 1 FROM public.order_cancellation_refunds WHERE id = p_refund AND account_id = p_account AND order_id = p_order) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  INSERT INTO public.order_cancellation_refund_voids (refund_id, account_id, order_id, reason, actor_user_id, actor_name)
    VALUES (p_refund, p_account, p_order, v_reason, p_actor, v_name)
    ON CONFLICT (refund_id) DO NOTHING;
  RETURN jsonb_build_object('ok', TRUE, 'changed', FOUND);
END $$;
ALTER FUNCTION public.void_order_cancellation_refund(UUID, UUID, UUID, UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.void_order_cancellation_refund(UUID, UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.void_order_cancellation_refund(UUID, UUID, UUID, UUID, TEXT) TO service_role;
