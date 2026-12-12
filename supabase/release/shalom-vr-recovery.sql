-- SHALOM-VR recovery: returns the SCHEMA to its state before migrations 20270115000000-000010.
-- Run as supabase_admin with: psql -X -v ON_ERROR_STOP=1 -f supabase/release/shalom-vr-recovery.sql
-- It REFUSES to run once VR has been used (any VR row or account switch on): from then on the only
-- recovery is switching VR off and keeping the schema. It restores no data and is not a backup.
BEGIN;
SET LOCAL lock_timeout = '5s';
LOCK TABLE public.order_logistics_settings, public.order_voucher_replacement_candidates, public.order_voucher_replacement_events, public.order_voucher_replacement_activations, public.order_voucher_destination_authorizations, public.order_voucher_recipient_authorizations IN ACCESS EXCLUSIVE MODE;
DO $guard$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_voucher_replacement_candidates) OR EXISTS (SELECT 1 FROM public.order_voucher_replacement_events) OR EXISTS (SELECT 1 FROM public.order_voucher_replacement_activations) OR EXISTS (SELECT 1 FROM public.order_voucher_destination_authorizations) OR EXISTS (SELECT 1 FROM public.order_voucher_recipient_authorizations)
     OR EXISTS (SELECT 1 FROM public.order_logistics_settings
                 WHERE shalom_voucher_replacement_enabled OR shalom_voucher_destination_change_enabled) THEN
    RAISE EXCEPTION 'vr_recovery_refused: VR already has data or an account switch on';
  END IF;
END $guard$;

DROP TRIGGER order_customer_voucher_claim_current ON public.order_customer_template_dispatches;

-- order_payments_check_evidence: definition of 20261204000019_order_payment_rpcs.sql
CREATE OR REPLACE FUNCTION public.order_payments_check_evidence(p_account UUID, p_order UUID, p_doc UUID)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT p_doc IS NULL OR EXISTS (
    SELECT 1 FROM public.order_documents d
     WHERE d.id = p_doc AND d.account_id = p_account AND d.order_id = p_order
       AND ((d.kind = 'payment_proof' AND d.status = 'active') OR (d.kind = 'voucher' AND d.status IN ('pending_review', 'validated')))
  )
$$;

-- correct_order_payment: definition of 20261204000019_order_payment_rpcs.sql
CREATE OR REPLACE FUNCTION public.correct_order_payment(
  p_account UUID, p_actor UUID, p_payment UUID, p_expected_version INTEGER, p_reason TEXT, p_request_key TEXT, p_amount TEXT, p_kind TEXT, p_method TEXT,
  p_operation_number TEXT, p_paid_at TIMESTAMPTZ, p_evidence UUID, p_notes TEXT, p_overpayment_reason TEXT DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  a RECORD;
  old public.order_payments%ROWTYPE;
  nw public.order_payments%ROWTYPE;
  v_amount NUMERIC(12, 2) := public.order_payments_parse_amount(p_amount);
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_over TEXT := NULLIF(btrim(p_overpayment_reason), '');
  f public.order_financials%ROWTYPE;
  v_total NUMERIC(12, 2);
  v_pending NUMERIC(12, 2);
  v_excess NUMERIC(12, 2) := 0;
  v_calc JSONB;
  v_calc2 JSONB;
  v_id UUID;
BEGIN
  SELECT * INTO a FROM public.order_payments_actor(p_account, p_actor);
  IF a.actor_role <> 'supervisor' THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  SELECT order_id INTO old.order_id FROM public.order_payments x WHERE x.id = p_payment AND x.account_id = p_account;
  IF old.order_id IS NULL THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF v_reason IS NULL OR char_length(v_reason) > 300 OR p_request_key IS NULL OR btrim(p_request_key) = '' OR char_length(p_request_key) > 100
     OR p_kind IS NULL OR p_kind NOT IN ('advance', 'balance', 'full', 'other') OR p_paid_at IS NULL OR p_paid_at > p_now + interval '1 day' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  PERFORM public.order_payments_lock(old.order_id);

  -- replay of the same correction (double click / retry)
  SELECT * INTO nw FROM public.order_payments x WHERE x.account_id = p_account AND x.request_key = p_request_key;
  IF FOUND THEN
    IF nw.supersedes_payment_id IS DISTINCT FROM p_payment OR nw.amount <> v_amount THEN RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023'; END IF;
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'payment_id', nw.id, 'status', nw.status);
  END IF;

  SELECT * INTO old FROM public.order_payments x WHERE x.id = p_payment AND x.account_id = p_account FOR UPDATE;
  IF p_expected_version IS NOT NULL AND old.row_version <> p_expected_version THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale'); END IF;
  IF old.status <> 'confirmed' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_correctable', 'status', old.status); END IF;
  IF NOT public.order_payments_check_evidence(p_account, old.order_id, p_evidence) THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_evidence'); END IF;

  UPDATE public.order_payments SET status = 'voided', voided_by = p_actor, voided_by_name = a.actor_name, voided_at = p_now, voided_reason = v_reason, row_version = row_version + 1 WHERE id = old.id;
  v_calc := public.order_payments_recalc(p_account, old.order_id, p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, old.id, 'payment_voided', p_actor, a.actor_name, old.amount, 'confirmed', 'voided',
    (v_calc->>'paid_before')::NUMERIC, (v_calc->>'paid_after')::NUMERIC, (v_calc->>'balance_before')::NUMERIC, (v_calc->>'balance_after')::NUMERIC,
    v_calc->>'status_before', v_calc->>'status_after', old.evidence_document_id, v_reason, jsonb_build_object('correction', TRUE), p_now);

  SELECT o.price INTO v_total FROM public.order_confirmations o WHERE o.id = old.order_id;
  SELECT * INTO f FROM public.order_financials x WHERE x.order_id = old.order_id;
  v_pending := GREATEST(v_total - f.paid_confirmed, 0);
  IF v_amount > v_pending THEN
    IF v_over IS NULL THEN RAISE EXCEPTION 'overpayment_reason_required' USING ERRCODE = '22023'; END IF;   -- rolls the whole correction back
    v_excess := v_amount - v_pending;
  END IF;

  BEGIN
    INSERT INTO public.order_payments (account_id, order_id, request_key, amount, kind, method, operation_number, paid_at, status, evidence_document_id, notes, source, supersedes_payment_id,
      overpayment_reason, registered_by, registered_by_name, registered_at, confirmed_by, confirmed_by_name, confirmed_at)
    VALUES (p_account, old.order_id, btrim(p_request_key), v_amount, p_kind, NULLIF(btrim(p_method), ''), NULLIF(btrim(p_operation_number), ''), p_paid_at, 'confirmed', p_evidence,
            NULLIF(btrim(p_notes), ''), 'manual', old.id, CASE WHEN v_excess > 0 THEN left(v_over, 300) END, p_actor, a.actor_name, p_now, p_actor, a.actor_name, p_now)
    RETURNING id INTO v_id;
  EXCEPTION WHEN unique_violation THEN
    IF SQLERRM LIKE '%one_live_evidence%' THEN RAISE EXCEPTION 'duplicate_evidence' USING ERRCODE = '22023'; END IF;
    IF SQLERRM LIKE '%one_live_operation%' THEN RAISE EXCEPTION 'duplicate_operation' USING ERRCODE = '22023'; END IF;
    RAISE;
  END;
  v_calc2 := public.order_payments_recalc(p_account, old.order_id, p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'payment_registered', p_actor, a.actor_name, v_amount, NULL, 'confirmed', f.paid_confirmed, f.paid_confirmed,
    v_pending, v_pending, v_calc->>'status_after', v_calc->>'status_after', p_evidence, v_reason, jsonb_build_object('supersedes', old.id), p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'payment_confirmed', p_actor, a.actor_name, v_amount, 'recorded', 'confirmed',
    (v_calc2->>'paid_before')::NUMERIC, (v_calc2->>'paid_after')::NUMERIC, (v_calc2->>'balance_before')::NUMERIC, (v_calc2->>'balance_after')::NUMERIC,
    v_calc2->>'status_before', v_calc2->>'status_after', p_evidence, NULL, jsonb_build_object('kind', p_kind, 'correction', TRUE), p_now);
  PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'payment_corrected', p_actor, a.actor_name, v_amount, 'confirmed', 'confirmed',
    (v_calc->>'paid_before')::NUMERIC, (v_calc2->>'paid_after')::NUMERIC, (v_calc->>'balance_before')::NUMERIC, (v_calc2->>'balance_after')::NUMERIC,
    v_calc->>'status_before', v_calc2->>'status_after', p_evidence, v_reason, jsonb_build_object('voided_payment', old.id, 'amount_before', old.amount, 'amount_after', v_amount), p_now);
  IF v_excess > 0 THEN
    PERFORM public.order_payments_log(p_account, old.order_id, v_id, 'overpayment_exception', p_actor, a.actor_name, v_amount, 'recorded', 'confirmed',
      (v_calc2->>'paid_before')::NUMERIC, (v_calc2->>'paid_after')::NUMERIC, (v_calc2->>'balance_before')::NUMERIC, (v_calc2->>'balance_after')::NUMERIC,
      v_calc2->>'status_before', v_calc2->>'status_after', p_evidence, v_over, jsonb_build_object('excess', v_excess), p_now);
  END IF;
  PERFORM public.order_payments_after_change(p_account, old.order_id, p_actor, a.actor_name, p_now);
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'payment_id', v_id, 'voided_payment_id', old.id, 'status', 'confirmed', 'financial_status', v_calc2->>'status_after',
    'paid_confirmed', (v_calc2->>'paid_after')::NUMERIC, 'pending_balance', (v_calc2->>'balance_after')::NUMERIC, 'overpayment', v_excess > 0);
END;
$$;

-- order_logistics_guard: definition of 20261227000000_shalom_voucher_direct_ready.sql
CREATE OR REPLACE FUNCTION public.order_logistics_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_order_account UUID;
  v_doc RECORD;
  v_dispatch RECORD;
  v_cd RECORD;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT o.account_id INTO v_order_account FROM public.order_confirmations o WHERE o.id = NEW.order_id;
    IF v_order_account IS DISTINCT FROM NEW.account_id THEN
      RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
    END IF;
    -- SPS: the mode is decided HERE, once, whatever the caller sent.
    IF NEW.ready_via_voucher_dispatch_id IS NOT NULL THEN
      RAISE EXCEPTION 'ready_via_voucher_dispatch_id cannot be set on insert' USING ERRCODE = '22023';
    END IF;
    NEW.packaging_mode := CASE WHEN EXISTS (
        SELECT 1
          FROM public.order_logistics_settings s
          JOIN public.order_confirmations o ON o.id = NEW.order_id AND o.account_id = NEW.account_id
         WHERE s.account_id = NEW.account_id AND s.shalom_voucher_direct_from IS NOT NULL AND o.created_at >= s.shalom_voucher_direct_from
      ) AND COALESCE((SELECT t.tracking_mode FROM public.order_tracking_modes t WHERE t.account_id = NEW.account_id AND t.order_id = NEW.order_id), 'shalom') = 'shalom'
      THEN 'voucher_direct' ELSE 'standard' END;
  ELSE
    IF NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.account_id IS DISTINCT FROM OLD.account_id OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'order_logistics identity is immutable' USING ERRCODE = '42501';
    END IF;
    IF OLD.status = 'ready_for_dispatch' THEN
      RAISE EXCEPTION 'a ready_for_dispatch order is final for PR-04' USING ERRCODE = '42501';
    END IF;
    -- SPS: the mode never changes; the direct link is written only by the voucher_validated -> ready_for_dispatch transition.
    IF NEW.packaging_mode IS DISTINCT FROM OLD.packaging_mode THEN
      RAISE EXCEPTION 'packaging_mode is immutable' USING ERRCODE = '42501';
    END IF;
    IF NEW.ready_via_voucher_dispatch_id IS DISTINCT FROM OLD.ready_via_voucher_dispatch_id AND NOT (
      OLD.status = 'voucher_validated' AND NEW.status = 'ready_for_dispatch' AND NEW.packaging_mode = 'voucher_direct' AND NEW.ready_via_voucher_dispatch_id IS NOT NULL
    ) THEN
      RAISE EXCEPTION 'ready_via_voucher_dispatch_id is only set by the direct transition' USING ERRCODE = '22023';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
      (OLD.status = 'pending_voucher' AND NEW.status = 'voucher_validated')
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'packing')
      OR (OLD.status = 'packing' AND NEW.status = 'ready_for_dispatch')
      -- SPS: the only new transition
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'ready_for_dispatch' AND NEW.packaging_mode = 'voucher_direct' AND NEW.ready_via_voucher_dispatch_id IS NOT NULL)
    ) THEN
      RAISE EXCEPTION 'illegal logistics status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
    IF OLD.status IN ('packing') AND NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id THEN
      RAISE EXCEPTION 'the voucher is frozen once packaging started' USING ERRCODE = '22023';
    END IF;
    IF NEW.version <= OLD.version THEN
      RAISE EXCEPTION 'version must increase' USING ERRCODE = '22023';
    END IF;
  END IF;

  IF NEW.voucher_document_id IS NOT NULL THEN
    SELECT d.account_id, d.order_id, d.kind, d.status INTO v_doc FROM public.order_documents d WHERE d.id = NEW.voucher_document_id;
    IF v_doc.account_id IS DISTINCT FROM NEW.account_id OR v_doc.order_id IS DISTINCT FROM NEW.order_id
       OR v_doc.kind IS DISTINCT FROM 'voucher' OR v_doc.status IS DISTINCT FROM 'validated' THEN
      RAISE EXCEPTION 'voucher does not belong to the order or is not validated' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.evidence_document_id IS NOT NULL THEN
    SELECT d.account_id, d.order_id, d.kind, d.status INTO v_doc FROM public.order_documents d WHERE d.id = NEW.evidence_document_id;
    IF v_doc.account_id IS DISTINCT FROM NEW.account_id OR v_doc.order_id IS DISTINCT FROM NEW.order_id
       OR v_doc.kind IS DISTINCT FROM 'evidence' OR v_doc.status IS DISTINCT FROM 'active' THEN
      RAISE EXCEPTION 'evidence does not belong to the order' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.completed_dispatch_id IS NOT NULL THEN
    SELECT t.account_id, t.order_id, t.status INTO v_dispatch FROM public.order_template_dispatches t WHERE t.id = NEW.completed_dispatch_id;
    IF v_dispatch.account_id IS DISTINCT FROM NEW.account_id OR v_dispatch.order_id IS DISTINCT FROM NEW.order_id OR v_dispatch.status IS DISTINCT FROM 'sent' THEN
      RAISE EXCEPTION 'dispatch does not belong to the order or was not sent' USING ERRCODE = '42501';
    END IF;
  END IF;
  -- SPS: the direct link must be a SENT customer voucher dispatch of THIS order and THIS validated voucher.
  IF NEW.ready_via_voucher_dispatch_id IS NOT NULL THEN
    SELECT t.account_id, t.order_id, t.kind, t.status, t.voucher_document_id INTO v_cd
      FROM public.order_customer_template_dispatches t WHERE t.id = NEW.ready_via_voucher_dispatch_id;
    IF v_cd.account_id IS DISTINCT FROM NEW.account_id OR v_cd.order_id IS DISTINCT FROM NEW.order_id OR v_cd.kind IS DISTINCT FROM 'voucher'
       OR v_cd.status IS DISTINCT FROM 'sent' OR v_cd.voucher_document_id IS DISTINCT FROM NEW.voucher_document_id THEN
      RAISE EXCEPTION 'voucher dispatch does not belong to the order or was not sent' USING ERRCODE = '42501';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

-- order_voucher_notice_sent: definition of 20261207000002_processed_requires_voucher_notice.sql
create or replace function public.order_voucher_notice_sent(p_account_id uuid, p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.order_logistics_access(p_account_id) and exists (
    select 1
      from public.order_logistics l
      join public.order_documents doc
        on doc.id = l.voucher_document_id and doc.account_id = l.account_id and doc.order_id = l.order_id
       and doc.kind = 'voucher' and doc.status = 'validated'
      join public.order_customer_template_dispatches d
        on d.account_id = l.account_id and d.order_id = l.order_id and d.voucher_document_id = l.voucher_document_id
       and d.kind = 'voucher' and d.status = 'sent'
      left join public.messages m on m.id = d.message_row_id
     where l.account_id = p_account_id and l.order_id = p_order_id
       and m.status is distinct from 'failed'
  )
$$;

DROP TABLE public.order_voucher_replacement_candidates, public.order_voucher_replacement_events, public.order_voucher_replacement_activations, public.order_voucher_destination_authorizations, public.order_voucher_recipient_authorizations;
DROP FUNCTION public.stage_shalom_voucher_replacement;
DROP FUNCTION public.review_shalom_voucher_replacement;
DROP FUNCTION public.withdraw_shalom_voucher_replacement;
DROP FUNCTION public.activate_shalom_voucher_replacement;
DROP FUNCTION public.authorize_shalom_voucher_destination;
DROP FUNCTION public.authorize_shalom_voucher_recipient;
DROP FUNCTION public.order_voucher_replacement_events_guard;
DROP FUNCTION public.order_voucher_replacement_activations_guard;
DROP FUNCTION public.order_voucher_replacement_transition_allowed;
DROP FUNCTION public.guard_current_customer_voucher_claim;
DROP FUNCTION public.order_vr_destination_audit_guard;
DROP FUNCTION public.order_vr_recipient_audit_guard;
DROP FUNCTION public.order_vr_recipient_dni;
ALTER TABLE public.order_logistics_settings
  DROP COLUMN shalom_voucher_replacement_enabled,
  DROP COLUMN shalom_voucher_destination_change_enabled;
NOTIFY pgrst, 'reload schema';
COMMIT;
