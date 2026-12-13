-- SHALOM-LOAD-03B1: administrative closure also fences registration and refresh.
-- All four existing functions keep their signatures, owners and grants.
-- No existing data is changed. The closure trigger and the claim gate remain intact.
begin;

CREATE OR REPLACE FUNCTION public.register_order_shipment(
  p_account UUID, p_actor UUID, p_order UUID, p_number TEXT, p_code TEXT, p_source TEXT DEFAULT 'manual', p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_shipments_actor(p_account, p_actor, FALSE);
  v_number TEXT := btrim(p_number);
  v_code TEXT := upper(btrim(p_code));
  s public.order_shipments%ROWTYPE;
  v_status TEXT;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  -- Match H1 and serialize the INSERT with cancellation and manual delivery.
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_shipments_lock(p_order);
  -- Same shipment lock as the closure's AFTER INSERT trigger: a writer that wins
  -- the lock first is stopped by the closing transaction; a later writer is refused.
  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id = p_account AND c.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stopped');
  END IF;
  IF v_number !~ '^[0-9]{6,12}$' OR v_code !~ '^[A-Z0-9]{3,6}$' OR p_source NOT IN ('manual', 'ocr_prefill') THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_identifier');
  END IF;

  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order;
  IF FOUND THEN
    IF s.tracking_number = v_number AND s.tracking_code = v_code THEN
      RETURN jsonb_build_object('ok', TRUE, 'created', FALSE, 'shipment_id', s.id, 'identifier_version', s.identifier_version);
    END IF;
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'already_registered');
  END IF;

  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  IF v_status IS DISTINCT FROM 'ready_for_dispatch' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_ready_for_dispatch');
  END IF;

  INSERT INTO public.order_shipments (order_id, account_id, tracking_number, tracking_code, identifier_source, next_poll_at, created_by)
  VALUES (p_order, p_account, v_number, v_code, p_source, p_now, p_actor)
  RETURNING * INTO s;

  PERFORM public.order_shipments_log(p_account, p_order, 'shipment_registered', NULL, NULL, 1, p_actor, v_name,
    jsonb_build_object('source', p_source, 'number', public.order_shipments_mask(v_number), 'code', public.order_shipments_mask(v_code),
                       'hash', left(md5(v_number || '|' || v_code), 12)));
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE, 'shipment_id', s.id, 'identifier_version', 1);
END;
$$;

CREATE OR REPLACE FUNCTION public.request_shipment_refresh(
  p_account UUID, p_actor UUID, p_order UUID, p_min_interval_seconds INTEGER DEFAULT 300, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_shipments_actor(p_account, p_actor, FALSE);
  s public.order_shipments%ROWTYPE;
  v_wait INTEGER;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_shipments_lock(p_order);
  -- Same shipment lock as the closure's AFTER INSERT trigger: a writer that wins
  -- the lock first is stopped by the closing transaction; a later writer is refused.
  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id = p_account AND c.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stopped');
  END IF;
  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'no_shipment'); END IF;
  IF s.tracking_state = 'delivered' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'delivered_locked'); END IF;
  IF s.tracking_state = 'stopped' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stopped'); END IF;
  IF s.refresh_requested_at IS NOT NULL AND s.refresh_requested_at > p_now - make_interval(secs => p_min_interval_seconds) THEN
    v_wait := CEIL(EXTRACT(EPOCH FROM (s.refresh_requested_at + make_interval(secs => p_min_interval_seconds) - p_now)))::INTEGER;
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'rate_limited', 'retry_after_seconds', GREATEST(v_wait, 1));
  END IF;

  UPDATE public.order_shipments SET refresh_requested_at = p_now, next_poll_at = p_now,
         tracking_state = 'active', consecutive_failures = 0, first_failure_at = NULL
   WHERE id = s.id;
  IF s.tracking_state = 'requires_attention' THEN
    PERFORM public.order_shipments_log(p_account, p_order, 'attention_cleared', NULL, NULL, s.identifier_version, p_actor, v_name, jsonb_build_object('by', 'refresh'));
  END IF;
  PERFORM public.order_shipments_log(p_account, p_order, 'refresh_requested', NULL, NULL, s.identifier_version, p_actor, v_name, '{}'::jsonb);
  RETURN jsonb_build_object('ok', TRUE);
END;
$$;

CREATE OR REPLACE FUNCTION public.correct_order_shipment_identifier(
  p_account UUID, p_actor UUID, p_order UUID, p_number TEXT, p_code TEXT, p_expected_version INTEGER DEFAULT NULL, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_name TEXT := public.order_shipments_actor(p_account, p_actor, FALSE);
  v_number TEXT := btrim(p_number);
  v_code TEXT := upper(btrim(p_code));
  s public.order_shipments%ROWTYPE;
  v_new INTEGER;
BEGIN
  PERFORM public.order_logistics_require_order(p_account, p_order);
  PERFORM public.order_shipments_lock(p_order);
  -- Same shipment lock as the closure's AFTER INSERT trigger: a writer that wins
  -- the lock first is stopped by the closing transaction; a later writer is refused.
  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id = p_account AND c.order_id = p_order) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stopped');
  END IF;
  IF v_number !~ '^[0-9]{6,12}$' OR v_code !~ '^[A-Z0-9]{3,6}$' THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'invalid_identifier');
  END IF;
  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'no_shipment'); END IF;
  IF s.tracking_state = 'delivered' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'delivered_locked'); END IF;
  IF s.tracking_state = 'stopped' THEN RETURN jsonb_build_object('ok', FALSE, 'reason', 'stopped'); END IF;
  IF p_expected_version IS NOT NULL AND p_expected_version <> s.identifier_version THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'stale', 'identifier_version', s.identifier_version);
  END IF;
  IF s.tracking_number = v_number AND s.tracking_code = v_code THEN
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'identifier_version', s.identifier_version);
  END IF;

  v_new := s.identifier_version + 1;
  UPDATE public.order_shipments SET
    tracking_number = v_number, tracking_code = v_code, identifier_version = v_new, identifier_source = 'manual',
    logistic_status = NULL, status_changed_at = NULL, destination_entered_at = NULL, destination_entered_source = NULL,
    last_raw = NULL, last_raw_hash = NULL, last_applied_started_at = NULL, last_success_at = NULL,
    tracking_state = 'active', consecutive_failures = 0, first_failure_at = NULL, last_error_kind = NULL, last_error_code = NULL,
    claim_token = NULL, lease_until = NULL, next_poll_at = p_now
  WHERE id = s.id;

  PERFORM public.order_shipments_resolve_alerts(p_account, p_order, 'left_destination', p_actor, v_name, v_new, p_now);
  PERFORM public.order_shipments_log(p_account, p_order, 'identifier_corrected', s.logistic_status, NULL, v_new, p_actor, v_name,
    jsonb_build_object('previous_version', s.identifier_version,
      'old_number', public.order_shipments_mask(s.tracking_number), 'old_code', public.order_shipments_mask(s.tracking_code), 'old_hash', left(md5(s.tracking_number || '|' || s.tracking_code), 12),
      'new_number', public.order_shipments_mask(v_number), 'new_code', public.order_shipments_mask(v_code), 'new_hash', left(md5(v_number || '|' || v_code), 12)));
  RETURN jsonb_build_object('ok', TRUE, 'changed', TRUE, 'identifier_version', v_new);
END;
$$;

CREATE OR REPLACE FUNCTION public.order_shipments_classify_voucher(p_account UUID, p_order UUID, p_historical BOOLEAN)
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE
  d public.order_documents%ROWTYPE;
  s public.order_shipments%ROWTYPE;
  g RECORD;
  v_status TEXT;
  v_out JSONB;
  v_in_use BOOLEAN;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.order_confirmations o WHERE o.id = p_order AND o.account_id = p_account) THEN
    RETURN jsonb_build_object('outcome', 'order_not_found');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id = p_account AND c.order_id = p_order) THEN
    RETURN jsonb_build_object('outcome', 'finalized');
  END IF;
  SELECT l.status INTO v_status FROM public.order_logistics l WHERE l.order_id = p_order AND l.account_id = p_account;
  SELECT x.* INTO d FROM public.order_logistics l
    JOIN public.order_documents x ON x.id = l.voucher_document_id AND x.account_id = l.account_id AND x.order_id = l.order_id
   WHERE l.order_id = p_order AND l.account_id = p_account AND x.kind = 'voucher' AND x.status = 'validated';
  IF d.id IS NULL THEN
    RETURN jsonb_build_object('outcome', 'no_validated_voucher', 'logistics_status', v_status);
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
     WHERE tm.account_id = p_account AND tm.order_id = p_order AND tm.tracking_mode = 'manual'
  ) THEN
    RETURN jsonb_build_object('outcome', 'manual_tracking', 'document_id', d.id, 'logistics_status', v_status);
  END IF;
  SELECT * INTO g FROM public.order_shipments_voucher_guide(d.reviewed_data);
  v_out := jsonb_build_object('document_id', d.id, 'logistics_status', v_status, 'number', g.guide_number, 'code', g.guide_code);

  IF NOT COALESCE((SELECT i.logistics_mvp_enabled FROM public.order_integration_settings i WHERE i.account_id = p_account), FALSE)
     OR NOT COALESCE((SELECT t.shalom_tracking_enabled FROM public.order_shipment_settings t WHERE t.account_id = p_account), FALSE) THEN
    RETURN v_out || jsonb_build_object('outcome', 'account_disabled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.order_id = p_order AND c.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'cancelled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_finalizations f WHERE f.order_id = p_order AND f.account_id = p_account AND f.cleared_at IS NULL) THEN
    RETURN v_out || jsonb_build_object('outcome', 'finalized');
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_manual_deliveries m WHERE m.order_id = p_order AND m.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'manually_delivered');
  END IF;
  IF p_historical AND EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions e WHERE e.order_id = p_order AND e.account_id = p_account) THEN
    RETURN v_out || jsonb_build_object('outcome', 'list_excluded');
  END IF;
  IF g.guide_state <> 'ok' THEN
    RETURN v_out || jsonb_build_object('outcome', g.guide_state);
  END IF;

  -- the same guide on another live order of the SAME account (tracked, or on its validated voucher): never resolved by picking one
  v_in_use := public.order_shipments_guide_in_use(p_account, p_order, g.guide_number, g.guide_code);

  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order AND x.account_id = p_account;
  IF s.id IS NOT NULL THEN
    v_out := v_out || jsonb_build_object('identifier_version', s.identifier_version, 'suspended', s.suspended_at IS NOT NULL);
    IF s.tracking_state = 'stopped' THEN
      RETURN v_out || jsonb_build_object('outcome', 'tracking_closed');
    END IF;
    IF s.tracking_number = g.guide_number AND s.tracking_code = g.guide_code THEN
      RETURN v_out || jsonb_build_object('outcome', 'already_tracked');
    END IF;
    IF s.tracking_state = 'delivered' THEN
      RETURN v_out || jsonb_build_object('outcome', 'tracking_closed');
    END IF;
    IF v_in_use THEN
      RETURN v_out || jsonb_build_object('outcome', 'guide_in_use');
    END IF;
    -- a guide a PERSON typed is never overwritten by the automation; only a guide that came from a voucher follows its replacement
    IF s.identifier_source <> 'voucher_auto' THEN
      RETURN v_out || jsonb_build_object('outcome', 'identifier_conflict');
    END IF;
  ELSIF v_in_use THEN
    RETURN v_out || jsonb_build_object('outcome', 'guide_in_use');
  END IF;

  IF p_historical AND EXISTS (
      SELECT 1 FROM public.order_documents o
       CROSS JOIN LATERAL public.order_shipments_voucher_guide(o.reviewed_data) og
       WHERE o.account_id = p_account AND o.order_id = p_order AND o.kind = 'voucher' AND o.status = 'pending_review' AND o.id <> d.id
         AND og.guide_state = 'ok' AND (og.guide_number, og.guide_code) IS DISTINCT FROM (g.guide_number, g.guide_code)
    ) THEN
    RETURN v_out || jsonb_build_object('outcome', 'voucher_conflict');
  END IF;

  RETURN v_out || jsonb_build_object('outcome', CASE WHEN s.id IS NULL THEN 'eligible_register' ELSE 'eligible_correct' END);
END;
$$;

-- Defense in depth for any future or existing direct INSERT path. Never lock a
-- shipment row in a BEFORE UPDATE trigger: claim_shipment_polls has its own row lock.
create or replace function public.reject_shalom_insert_for_closed_order()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  perform public.order_shipments_lock(new.order_id);
  if exists (select 1 from public.order_admin_closures c
             where c.account_id = new.account_id and c.order_id = new.order_id) then
    raise exception 'administratively_closed_order' using errcode = '23514';
  end if;
  return new;
end;
$$;
alter function public.reject_shalom_insert_for_closed_order() owner to postgres;
revoke all on function public.reject_shalom_insert_for_closed_order() from public, anon, authenticated, service_role;
drop trigger if exists order_shipments_reject_closed_insert on public.order_shipments;
create trigger order_shipments_reject_closed_insert before insert on public.order_shipments
for each row execute function public.reject_shalom_insert_for_closed_order();

commit;
