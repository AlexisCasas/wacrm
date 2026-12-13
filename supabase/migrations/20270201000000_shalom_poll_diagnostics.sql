-- SHALOM-LOAD-03B2: bounded per-poll diagnostics, with the original RPC signature preserved.
-- Existing poll rows are append-only and are not backfilled. No request IDs, PII or raw provider text.
begin;
alter table public.order_shipment_polls
  add column if not exists provider_code text check (provider_code is null or (provider_code IN ('rate_limited','shalom_rate_limited','upstream_unavailable','not_found','invalid_identifier','shalom_auth_failed','shalom_login_unavailable','orden_no_disponible','bad_request','unauthorized','forbidden','invalid_api_key') OR provider_code ~ '^http_[1-5][0-9]{2}$')),
  add column if not exists queue_delay_ms bigint check (queue_delay_ms is null or queue_delay_ms >= 0);
comment on column public.order_shipment_polls.provider_code is 'Allowlisted machine code, not the normalized outcome; NULL when missing or unrecognized.';
comment on column public.order_shipment_polls.queue_delay_ms is 'Elapsed milliseconds from claimed next_poll_at to provider query start; NULL on legacy calls. Includes wait inside batch.';
CREATE OR REPLACE FUNCTION public.apply_shipment_poll(
  p_account UUID, p_order UUID, p_claim_token UUID, p_identifier_version INTEGER,
  p_started_at TIMESTAMPTZ, p_finished_at TIMESTAMPTZ, p_trigger TEXT, p_outcome TEXT,
  p_http_status INTEGER, p_latency_ms INTEGER, p_normalized TEXT, p_raw_summary JSONB, p_raw_hash TEXT,
  p_destination_at TIMESTAMPTZ, p_next_poll_at TIMESTAMPTZ, p_attention BOOLEAN, p_error_code TEXT,
  p_provider_code TEXT, p_queue_delay_ms BIGINT,
  p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  s public.order_shipments%ROWTYPE;
  v_ignored TEXT;
  v_kind TEXT;
  v_cur INTEGER;
  v_new INTEGER;
  v_changed BOOLEAN := FALSE;
  v_state TEXT;
  v_entered TIMESTAMPTZ;
  v_provider_code TEXT;
  v_queue_delay_ms BIGINT;
BEGIN
  IF p_outcome NOT IN ('ok', 'unknown_state', 'not_found', 'invalid_identifier', 'rate_limited', 'credentials', 'server_error', 'timeout', 'invalid_json', 'degraded_order', 'degraded_integration')
     OR p_trigger NOT IN ('cron', 'manual') OR p_started_at IS NULL OR p_finished_at IS NULL
     OR (p_outcome = 'ok' AND (p_normalized IS NULL OR p_normalized NOT IN ('at_origin', 'in_transit', 'at_destination', 'delivered'))) THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- Never persist arbitrary provider text or a credential. Unknown values are discarded.
  v_provider_code := CASE WHEN (p_provider_code IN ('rate_limited','shalom_rate_limited','upstream_unavailable','not_found','invalid_identifier','shalom_auth_failed','shalom_login_unavailable','orden_no_disponible','bad_request','unauthorized','forbidden','invalid_api_key') OR p_provider_code ~ '^http_[1-5][0-9]{2}$') THEN p_provider_code END;
  v_queue_delay_ms := CASE WHEN p_queue_delay_ms >= 0 THEN p_queue_delay_ms END;
  PERFORM public.order_shipments_lock(p_order);
  SELECT * INTO s FROM public.order_shipments x WHERE x.order_id = p_order AND x.account_id = p_account FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;

  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.account_id = p_account AND c.order_id = p_order) THEN v_ignored := 'not_active';
  ELSIF s.identifier_version IS DISTINCT FROM p_identifier_version THEN v_ignored := 'version_ignored';
  ELSIF s.tracking_state IN ('stopped', 'delivered') THEN v_ignored := 'not_active';
  ELSIF s.claim_token IS DISTINCT FROM p_claim_token THEN v_ignored := 'claim_lost';
  ELSIF s.last_applied_started_at IS NOT NULL AND p_started_at <= s.last_applied_started_at THEN v_ignored := 'stale_ignored';
  END IF;

  IF v_ignored IS NOT NULL THEN
    -- a stale answer that still holds the claim hands it back; any other ignored answer touches nothing
    IF v_ignored = 'stale_ignored' AND s.claim_token = p_claim_token THEN
      UPDATE public.order_shipments SET claim_token = NULL, lease_until = NULL WHERE id = s.id;
    END IF;
    INSERT INTO public.order_shipment_polls (account_id, order_id, identifier_version, claim_token, trigger, started_at, finished_at, outcome, http_status, latency_ms, normalized_status, raw_hash, error_code, provider_code, queue_delay_ms, applied, ignored_reason)
    VALUES (p_account, p_order, p_identifier_version, p_claim_token, p_trigger, p_started_at, p_finished_at, p_outcome, p_http_status, p_latency_ms, p_normalized, p_raw_hash, p_error_code, v_provider_code, v_queue_delay_ms, FALSE, v_ignored);
    RETURN jsonb_build_object('ok', TRUE, 'applied', FALSE, 'reason', v_ignored);
  END IF;

  v_kind := CASE
    WHEN p_outcome IN ('not_found', 'invalid_identifier', 'degraded_order') THEN 'order'
    WHEN p_outcome IN ('rate_limited', 'server_error', 'timeout', 'invalid_json', 'degraded_integration') THEN 'integration'
    WHEN p_outcome = 'credentials' THEN 'credentials'
    ELSE NULL END;

  -- common effects of an APPLIED answer
  UPDATE public.order_shipments SET last_polled_at = p_finished_at, last_applied_started_at = p_started_at, claim_token = NULL, lease_until = NULL
   WHERE id = s.id;
  v_state := s.tracking_state;

  IF p_outcome = 'ok' THEN
    UPDATE public.order_shipments SET last_success_at = p_finished_at, last_raw = p_raw_summary, last_raw_hash = p_raw_hash,
           consecutive_failures = 0, first_failure_at = NULL, last_error_kind = NULL, last_error_code = NULL, next_poll_at = p_next_poll_at,
           tracking_state = CASE WHEN tracking_state = 'requires_attention' THEN 'active' ELSE tracking_state END
     WHERE id = s.id;
    v_cur := public.order_shipments_rank(s.logistic_status);
    v_new := public.order_shipments_rank(p_normalized);
    IF v_new > v_cur THEN
      v_changed := TRUE;
      IF p_normalized = 'at_destination' THEN
        v_entered := LEAST(COALESCE(p_destination_at, p_finished_at), p_finished_at);
        UPDATE public.order_shipments SET logistic_status = 'at_destination', status_changed_at = p_finished_at, destination_episode = s.destination_episode + 1,
               destination_entered_at = v_entered, destination_entered_source = CASE WHEN p_destination_at IS NULL THEN 'observed' ELSE 'shalom' END
         WHERE id = s.id;
      ELSIF p_normalized = 'delivered' THEN
        UPDATE public.order_shipments SET logistic_status = 'delivered', tracking_state = 'delivered', status_changed_at = p_finished_at, next_poll_at = NULL
         WHERE id = s.id;
        v_state := 'delivered';
      ELSE
        UPDATE public.order_shipments SET logistic_status = p_normalized, status_changed_at = p_finished_at WHERE id = s.id;
      END IF;
      PERFORM public.order_shipments_log(p_account, p_order, 'status_changed', s.logistic_status, p_normalized, s.identifier_version, NULL, 'system',
        jsonb_build_object('trigger', p_trigger, 'raw_hash', p_raw_hash));
      IF p_normalized = 'delivered' THEN
        PERFORM public.order_shipments_log(p_account, p_order, 'delivered', s.logistic_status, 'delivered', s.identifier_version, NULL, 'system', '{}'::jsonb);
        PERFORM public.order_shipments_resolve_alerts(p_account, p_order, 'delivered', NULL, 'system', s.identifier_version, p_finished_at);
      END IF;
    ELSIF v_new < v_cur THEN
      -- never backwards by itself: recorded once, state untouched
      PERFORM public.order_shipments_log(p_account, p_order, 'regression_ignored', s.logistic_status, p_normalized, s.identifier_version, NULL, 'system',
        jsonb_build_object('trigger', p_trigger, 'raw_hash', p_raw_hash));
    END IF;
    IF s.tracking_state = 'requires_attention' THEN
      PERFORM public.order_shipments_log(p_account, p_order, 'attention_cleared', NULL, NULL, s.identifier_version, NULL, 'system', jsonb_build_object('by', 'poll'));
    END IF;

  ELSIF p_outcome = 'unknown_state' THEN
    -- a technically valid answer we cannot interpret: NOT an error and NOT a transition; visible as a technical exception
    UPDATE public.order_shipments SET last_success_at = p_finished_at, last_raw = p_raw_summary, last_raw_hash = p_raw_hash,
           consecutive_failures = 0, first_failure_at = NULL, last_error_kind = 'exception', last_error_code = 'unknown_status', next_poll_at = p_next_poll_at
     WHERE id = s.id;
    PERFORM public.order_shipments_log(p_account, p_order, 'exception_unknown_state', s.logistic_status, NULL, s.identifier_version, NULL, 'system',
      jsonb_build_object('trigger', p_trigger, 'raw_hash', p_raw_hash, 'raw', p_raw_summary));

  ELSIF v_kind = 'credentials' THEN
    -- GLOBAL: never counted against the order; the caller trips the breaker
    UPDATE public.order_shipments SET last_error_kind = 'credentials', last_error_code = COALESCE(p_error_code, 'credentials'), next_poll_at = COALESCE(p_next_poll_at, next_poll_at)
     WHERE id = s.id;

  ELSE
    UPDATE public.order_shipments SET consecutive_failures = s.consecutive_failures + 1, first_failure_at = COALESCE(s.first_failure_at, p_finished_at),
           last_error_kind = v_kind, last_error_code = COALESCE(p_error_code, p_outcome), next_poll_at = p_next_poll_at
     WHERE id = s.id;
    -- order-level errors (guide not found / invalid) only become "requires attention" after the configured window (the app decides p_attention);
    -- never from a single answer, and the guide / history are kept
    IF v_kind = 'order' AND p_attention AND s.tracking_state = 'active' THEN
      UPDATE public.order_shipments SET tracking_state = 'requires_attention', next_poll_at = NULL WHERE id = s.id;
      v_state := 'requires_attention';
      PERFORM public.order_shipments_log(p_account, p_order, 'requires_attention', s.logistic_status, NULL, s.identifier_version, NULL, 'system',
        jsonb_build_object('outcome', p_outcome, 'failures', s.consecutive_failures + 1));
    END IF;
  END IF;

  INSERT INTO public.order_shipment_polls (account_id, order_id, identifier_version, claim_token, trigger, started_at, finished_at, outcome, http_status, latency_ms, normalized_status, raw_hash, error_code, provider_code, queue_delay_ms, applied)
  VALUES (p_account, p_order, p_identifier_version, p_claim_token, p_trigger, p_started_at, p_finished_at, p_outcome, p_http_status, p_latency_ms, p_normalized, p_raw_hash, p_error_code, v_provider_code, v_queue_delay_ms, TRUE);
  RETURN jsonb_build_object('ok', TRUE, 'applied', TRUE, 'changed', v_changed, 'tracking_state', v_state);
END;
$$;
alter function public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, text, bigint, timestamptz) owner to postgres;
revoke all on function public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, text, bigint, timestamptz) from public, anon, authenticated, service_role;
grant execute on function public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, text, bigint, timestamptz) to service_role;

-- Legacy callers use the same body, without diagnostics. Required new arguments distinguish PostgREST overloads.
CREATE OR REPLACE FUNCTION public.apply_shipment_poll(
  p_account UUID, p_order UUID, p_claim_token UUID, p_identifier_version INTEGER,
  p_started_at TIMESTAMPTZ, p_finished_at TIMESTAMPTZ, p_trigger TEXT, p_outcome TEXT,
  p_http_status INTEGER, p_latency_ms INTEGER, p_normalized TEXT, p_raw_summary JSONB, p_raw_hash TEXT,
  p_destination_at TIMESTAMPTZ, p_next_poll_at TIMESTAMPTZ, p_attention BOOLEAN, p_error_code TEXT,
  p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
language sql
security definer
set search_path = public
as $$
  select public.apply_shipment_poll(p_account, p_order, p_claim_token, p_identifier_version,
    p_started_at, p_finished_at, p_trigger, p_outcome, p_http_status, p_latency_ms, p_normalized,
    p_raw_summary, p_raw_hash, p_destination_at, p_next_poll_at, p_attention, p_error_code,
    null::text, null::bigint, p_now);
$$;
alter function public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, timestamptz) owner to postgres;
revoke all on function public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, timestamptz) from public, anon, authenticated, service_role;
grant execute on function public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, timestamptz) to service_role;

-- Return the actual due time, not the priority-adjusted value; claim predicate and ordering are unchanged.
create or replace function public.claim_shipment_polls(
  p_limit integer default 5, p_lease_seconds integer default 600, p_order uuid default null, p_now timestamptz default now()
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_rows jsonb;
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_lease_seconds is null or p_lease_seconds < 5 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  with picked as (
    select s.id, s.next_poll_at, s.next_poll_at - case when s.logistic_status in ('in_transit', 'at_destination') then interval '2 hours' else interval '0' end as priority_at
      from public.order_shipments s
      join public.order_shipment_settings st on st.account_id = s.account_id and st.shalom_tracking_enabled
      join public.order_integration_settings ois on ois.account_id = s.account_id and ois.logistics_mvp_enabled
     where s.tracking_state = 'active'
       and s.next_poll_at is not null and s.next_poll_at <= p_now
       and (s.lease_until is null or s.lease_until < p_now)
       and (st.credentials_paused_until is null or st.credentials_paused_until <= p_now)
       and (p_order is null or s.order_id = p_order)
       and not exists (select 1 from public.order_admin_closures c where c.order_id = s.order_id and c.account_id = s.account_id)
     order by priority_at, s.next_poll_at, s.id
     limit p_limit
     for update of s skip locked
  ), claimed as (
    update public.order_shipments s set claim_token = gen_random_uuid(), lease_until = p_now + make_interval(secs => p_lease_seconds)
      from picked where s.id = picked.id
    returning s.id, s.order_id, s.account_id, s.tracking_number, s.tracking_code, s.identifier_version, s.claim_token, s.first_failure_at,
              s.consecutive_failures, s.logistic_status, s.next_poll_at
  )
  select coalesce(jsonb_agg(to_jsonb(c) - 'id' order by p.priority_at, p.next_poll_at, p.id), '[]'::jsonb) into v_rows from claimed c join picked p on p.id = c.id;
  return v_rows;
end;
$$;

commit;
