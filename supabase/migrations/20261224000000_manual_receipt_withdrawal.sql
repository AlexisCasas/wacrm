-- OLVA-FIX-02 / A. Manual carrier receipt withdrawal (correction of human errors).
-- ADDITIVE and append-only: no row, file or dispatch record is ever deleted or edited.
-- A withdrawn receipt is a normal document plus ONE immutable withdrawal row; the
-- original upload, its dispatches and its audit history stay intact.
-- Manual mode only. Does not read or write Shalom, vouchers, payments, DNI search or Flows.
BEGIN;

-- Shared by the FIX-02 audit tables: rows are history, never edited or removed.
CREATE OR REPLACE FUNCTION public.manual_corrections_append_only()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION 'manual_correction_history_is_append_only' USING ERRCODE = '42501';
END;
$$;
ALTER FUNCTION public.manual_corrections_append_only() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.manual_corrections_append_only() FROM PUBLIC, anon, authenticated, service_role;

CREATE TABLE IF NOT EXISTS public.order_manual_carrier_document_withdrawals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id uuid NOT NULL,
  order_id uuid NOT NULL,
  document_id uuid NOT NULL,
  request_key text NOT NULL,
  actor_user_id uuid NOT NULL,
  actor_role text NOT NULL,
  reason text NOT NULL,
  was_sent boolean NOT NULL DEFAULT false,
  supervisor_reviewed boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT manual_receipt_withdrawal_document_fk FOREIGN KEY (document_id, account_id, order_id)
    REFERENCES public.order_manual_carrier_documents (id, account_id, order_id),
  CONSTRAINT manual_receipt_withdrawal_once UNIQUE (account_id, document_id),
  CONSTRAINT manual_receipt_withdrawal_key_unique UNIQUE (account_id, request_key),
  CONSTRAINT manual_receipt_withdrawal_key_check CHECK (request_key ~ '^[A-Za-z0-9._:-]{1,100}$'),
  CONSTRAINT manual_receipt_withdrawal_role_check CHECK (actor_role IN ('logistics', 'supervisor')),
  CONSTRAINT manual_receipt_withdrawal_reason_check CHECK (
    char_length(reason) BETWEEN 1 AND 500 AND btrim(reason) <> '' AND reason !~ '[[:cntrl:]]'),
  CONSTRAINT manual_receipt_withdrawal_sent_review_check CHECK (NOT was_sent OR supervisor_reviewed)
);
CREATE INDEX IF NOT EXISTS manual_receipt_withdrawal_order_idx
  ON public.order_manual_carrier_document_withdrawals (account_id, order_id, created_at DESC);

ALTER TABLE public.order_manual_carrier_document_withdrawals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_manual_carrier_document_withdrawals FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.order_manual_carrier_document_withdrawals TO authenticated, service_role;
DROP POLICY IF EXISTS manual_receipt_withdrawal_read ON public.order_manual_carrier_document_withdrawals;
CREATE POLICY manual_receipt_withdrawal_read ON public.order_manual_carrier_document_withdrawals
  FOR SELECT USING (public.order_logistics_access(account_id));
DROP TRIGGER IF EXISTS trg_manual_receipt_withdrawal_append_only ON public.order_manual_carrier_document_withdrawals;
CREATE TRIGGER trg_manual_receipt_withdrawal_append_only
  BEFORE UPDATE OR DELETE ON public.order_manual_carrier_document_withdrawals
  FOR EACH ROW EXECUTE FUNCTION public.manual_corrections_append_only();

-- Defence in depth under the application checks: a withdrawn receipt can neither be
-- (re)claimed for a WhatsApp send nor selected for packaging, whatever code path asks.
CREATE OR REPLACE FUNCTION public.manual_receipt_dispatch_withdrawn_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF (TG_OP = 'INSERT' OR (NEW.status = 'claimed' AND OLD.status IS DISTINCT FROM 'claimed'))
     AND EXISTS (
       SELECT 1 FROM public.order_manual_carrier_document_withdrawals w
        WHERE w.account_id = NEW.account_id AND w.document_id = NEW.document_id) THEN
    RAISE EXCEPTION 'document_withdrawn' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.manual_receipt_dispatch_withdrawn_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.manual_receipt_dispatch_withdrawn_guard() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS trg_manual_receipt_dispatch_withdrawn_guard ON public.order_manual_carrier_receipt_dispatches;
CREATE TRIGGER trg_manual_receipt_dispatch_withdrawn_guard
  BEFORE INSERT OR UPDATE ON public.order_manual_carrier_receipt_dispatches
  FOR EACH ROW EXECUTE FUNCTION public.manual_receipt_dispatch_withdrawn_guard();

CREATE OR REPLACE FUNCTION public.manual_packaging_receipt_withdrawn_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.status = 'packing'
     AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'packing'
          OR NEW.receipt_document_id IS DISTINCT FROM OLD.receipt_document_id)
     AND EXISTS (
       SELECT 1 FROM public.order_manual_carrier_document_withdrawals w
        WHERE w.account_id = NEW.account_id AND w.document_id = NEW.receipt_document_id) THEN
    RAISE EXCEPTION 'receipt_withdrawn' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.manual_packaging_receipt_withdrawn_guard() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.manual_packaging_receipt_withdrawn_guard() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS trg_manual_packaging_receipt_withdrawn_guard ON public.order_manual_carrier_packaging;
CREATE TRIGGER trg_manual_packaging_receipt_withdrawn_guard
  BEFORE INSERT OR UPDATE ON public.order_manual_carrier_packaging
  FOR EACH ROW EXECUTE FUNCTION public.manual_packaging_receipt_withdrawn_guard();

-- Service-role only. p_actor/p_account come from the verified session.
-- Rules (all under the per-order advisory lock used by every manual operation):
--  * Logistics or Supervisor, mandatory reason (1..500 chars, no control chars).
--  * Manual mode only; the receipt must belong to the order.
--  * Any open/uncertain dispatch of the receipt blocks until reconciled.
--  * A receipt in use by an active packaging cycle blocks (restart packaging first).
--  * A receipt already SENT to the customer: Logistics is refused; Supervisor must acknowledge
--    that the WhatsApp message is NOT retracted.
--  * Idempotent per receipt and per request key. Nothing is deleted.
CREATE OR REPLACE FUNCTION public.withdraw_manual_carrier_document(
  p_account uuid, p_actor uuid, p_order uuid, p_document uuid,
  p_request_key text, p_reason text, p_ack_sent boolean DEFAULT false
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_reason text := NULLIF(btrim(p_reason), '');
  v_role public.operational_role_enum;
  v_prior public.order_manual_carrier_document_withdrawals%ROWTYPE;
  v_sent boolean;
BEGIN
  PERFORM public.order_logistics_actor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  IF p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9._:-]{1,100}$' OR p_document IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'invalid_request');
  END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 500 OR v_reason ~ '[[:cntrl:]]' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'reason_required');
  END IF;
  PERFORM public.order_logistics_lock(p_order);

  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes m
     WHERE m.account_id = p_account AND m.order_id = p_order AND m.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'manual_mode_required');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_manual_carrier_documents d
     WHERE d.id = p_document AND d.account_id = p_account AND d.order_id = p_order
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'document_not_found');
  END IF;

  SELECT * INTO v_prior FROM public.order_manual_carrier_document_withdrawals w
   WHERE w.account_id = p_account AND w.request_key = p_request_key;
  IF FOUND THEN
    IF v_prior.document_id = p_document AND v_prior.order_id = p_order THEN
      RETURN jsonb_build_object('ok', true, 'changed', false, 'status', 'withdrawn', 'withdrawal_id', v_prior.id);
    END IF;
    RETURN jsonb_build_object('ok', false, 'reason', 'request_key_conflict');
  END IF;
  SELECT * INTO v_prior FROM public.order_manual_carrier_document_withdrawals w
   WHERE w.account_id = p_account AND w.document_id = p_document;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', true, 'changed', false, 'status', 'withdrawn', 'withdrawal_id', v_prior.id);
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_manual_carrier_receipt_dispatches r
     WHERE r.account_id = p_account AND r.document_id = p_document
       AND r.status IN ('claimed', 'sending', 'uncertain')
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'dispatch_unreconciled');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_manual_carrier_packaging k
     WHERE k.account_id = p_account AND k.order_id = p_order
       AND k.receipt_document_id = p_document AND k.status IN ('packing', 'processed', 'finalized')
  ) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'receipt_in_use');
  END IF;

  SELECT p.operational_role INTO v_role FROM public.profiles p
   WHERE p.account_id = p_account AND p.user_id = p_actor;
  v_sent := EXISTS (
    SELECT 1 FROM public.order_manual_carrier_receipt_dispatches r
     WHERE r.account_id = p_account AND r.document_id = p_document AND r.status = 'sent');
  IF v_sent THEN
    IF v_role IS DISTINCT FROM 'supervisor' THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'supervisor_review_required');
    END IF;
    IF p_ack_sent IS NOT TRUE THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'sent_acknowledgement_required');
    END IF;
  END IF;

  INSERT INTO public.order_manual_carrier_document_withdrawals
    (account_id, order_id, document_id, request_key, actor_user_id, actor_role, reason, was_sent, supervisor_reviewed)
  VALUES (p_account, p_order, p_document, p_request_key, p_actor, v_role::text, v_reason, v_sent, v_sent)
  RETURNING * INTO v_prior;
  RETURN jsonb_build_object('ok', true, 'changed', true, 'status', 'withdrawn', 'withdrawal_id', v_prior.id,
    'was_sent', v_sent);
END;
$$;
ALTER FUNCTION public.withdraw_manual_carrier_document(uuid, uuid, uuid, uuid, text, text, boolean) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.withdraw_manual_carrier_document(uuid, uuid, uuid, uuid, text, text, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.withdraw_manual_carrier_document(uuid, uuid, uuid, uuid, text, text, boolean)
  TO service_role;

COMMENT ON TABLE public.order_manual_carrier_document_withdrawals IS
  'FIX-02: immutable record that a manual carrier receipt was withdrawn (who, when, why). The document, its file and its dispatches are never deleted.';

COMMIT;
