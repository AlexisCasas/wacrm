-- H2 migration source. Generated migration is created by the pinned CLI on an isolated runner.
-- Singleton: one WACRM provider admission gate across accounts, cron and manual requests.
CREATE TABLE public.shalom_provider_circuit (
  id smallint PRIMARY KEY CHECK (id = 1),
  mode text NOT NULL DEFAULT 'normal' CHECK (mode IN ('normal','open','recovery','blocked')),
  failures smallint NOT NULL DEFAULT 0 CHECK (failures BETWEEN 0 AND 3),
  level smallint NOT NULL DEFAULT 0 CHECK (level BETWEEN 0 AND 5),
  recovery_stage smallint NOT NULL DEFAULT 0 CHECK (recovery_stage BETWEEN 0 AND 2),
  next_probe_ms bigint CHECK (next_probe_ms BETWEEN 0 AND 253402300799999),
  reason text CHECK (reason IN ('outage','rate','auth','infrastructure')),
  owner_token uuid,
  lease_until timestamptz,
  attempt_budget integer NOT NULL DEFAULT 0 CHECK (attempt_budget BETWEEN 0 AND 50),
  attempts integer NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND attempt_budget),
  last_http_status integer CHECK (last_http_status BETWEEN 100 AND 599),
  last_provider_code text CHECK (last_provider_code IN ('rate_limited','shalom_rate_limited','upstream_unavailable','not_found','invalid_identifier','shalom_auth_failed','shalom_login_unavailable','orden_no_disponible','bad_request','unauthorized','forbidden','invalid_api_key') OR last_provider_code ~ '^http_[1-5][0-9]{2}$'),
  last_request_id text CHECK (last_request_id ~ '^[0-7][0-9A-HJKMNP-TV-Z]{25}$'),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK ((mode = 'open') = (next_probe_ms IS NOT NULL)),
  CHECK ((mode = 'normal' AND reason IS NULL AND level = 0 AND recovery_stage = 0) OR (mode <> 'normal' AND reason IS NOT NULL AND level >= 1)),
  CHECK (mode = 'recovery' OR recovery_stage = 0),
  CHECK ((owner_token IS NULL AND lease_until IS NULL AND attempt_budget = 0 AND attempts = 0) OR (owner_token IS NOT NULL AND lease_until IS NOT NULL AND attempt_budget > 0))
);
INSERT INTO public.shalom_provider_circuit (id) VALUES (1);
ALTER TABLE public.shalom_provider_circuit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.shalom_provider_circuit FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, UPDATE ON TABLE public.shalom_provider_circuit TO service_role;

-- State is returned only to the service role. Never use the provider's clock for lease expiry.
CREATE FUNCTION public.acquire_shalom_provider_circuit(p_now_ms bigint, p_limit integer, p_lease_seconds integer, p_manual boolean)
RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $$
DECLARE s public.shalom_provider_circuit%ROWTYPE; n integer; t uuid; wall timestamptz;
BEGIN
  IF p_now_ms IS NULL OR p_now_ms NOT BETWEEN 0 AND 253402300499999 OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50 OR p_lease_seconds IS NULL OR p_lease_seconds NOT BETWEEN 30 AND 180 OR p_manual IS NULL THEN
    RAISE EXCEPTION 'invalid circuit admission' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO STRICT s FROM public.shalom_provider_circuit WHERE id = 1 FOR UPDATE;
  wall := clock_timestamp();
  IF s.owner_token IS NOT NULL AND s.lease_until > wall THEN RETURN jsonb_build_object('ok',false,'reason','busy'); END IF;
  IF s.owner_token IS NOT NULL THEN
    -- A crashed/uncertain worker is never replaced by unrestricted normal traffic.
    -- Preserve even a long provider Retry-After and never unblock a blocked circuit.
    UPDATE public.shalom_provider_circuit SET
      mode = CASE WHEN mode = 'blocked' THEN 'blocked' ELSE 'open' END,
      reason = CASE WHEN mode = 'blocked' THEN reason ELSE 'infrastructure' END,
      level = GREATEST(level,1), recovery_stage = 0,
      next_probe_ms = CASE WHEN mode = 'blocked' THEN NULL ELSE GREATEST(COALESCE(next_probe_ms,0),p_now_ms+300000) END,
      owner_token = NULL, lease_until = NULL, attempt_budget = 0, attempts = 0, updated_at = wall
    WHERE id = 1 RETURNING * INTO s;
  END IF;
  IF s.mode = 'blocked' THEN RETURN jsonb_build_object('ok',false,'reason','blocked'); END IF;
  IF p_manual AND s.mode <> 'normal' THEN RETURN jsonb_build_object('ok',false,'reason','circuit_paused'); END IF;
  IF s.mode = 'open' AND s.next_probe_ms > p_now_ms THEN RETURN jsonb_build_object('ok',false,'reason','circuit_paused'); END IF;
  n := CASE WHEN s.mode = 'open' OR p_manual THEN 1 WHEN s.mode = 'recovery' THEN LEAST(p_limit,(ARRAY[3,5,10])[s.recovery_stage+1]) ELSE p_limit END;
  t := gen_random_uuid();
  UPDATE public.shalom_provider_circuit SET owner_token=t, lease_until=wall+make_interval(secs=>p_lease_seconds), attempt_budget=n, attempts=0, updated_at=wall WHERE id=1;
  RETURN jsonb_build_object('ok',true,'token',t,'budget',n,'state',jsonb_build_object('mode',s.mode,'failures',s.failures,'level',s.level,'recoveryStage',s.recovery_stage,'nextProbeAt',s.next_probe_ms,'reason',s.reason));
END $$;

-- Each attempt requires a fresh fenced reservation, including enough wall-clock lease remaining.
CREATE FUNCTION public.reserve_shalom_provider_attempt(p_token uuid,p_required_ms integer)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $$
BEGIN
  IF p_required_ms IS NULL OR p_required_ms NOT BETWEEN 1 AND 120000 THEN RETURN false; END IF;
  UPDATE public.shalom_provider_circuit SET attempts=attempts+1,updated_at=clock_timestamp()
  WHERE id=1 AND owner_token=p_token AND lease_until>clock_timestamp()+p_required_ms*interval '1 millisecond'
    AND attempts<attempt_budget AND mode<>'blocked' AND (mode<>'open' OR attempts=0);
  RETURN FOUND;
END $$;

-- State is saved after each response BEFORE applying the shipment result; owner-token and unexpired lease fence every write.
-- A diagnostic is optional on batch completion; no free-text or provider payload can enter the singleton.
CREATE FUNCTION public.save_shalom_provider_circuit(p_token uuid,p_state jsonb,p_release boolean,p_diagnostic boolean,p_http_status integer,p_provider_code text,p_request_id text)
RETURNS boolean LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $$
BEGIN
  IF p_state IS NULL OR jsonb_typeof(p_state)<>'object' OR p_release IS NULL OR p_diagnostic IS NULL THEN RETURN false; END IF;
  UPDATE public.shalom_provider_circuit SET
    mode=p_state->>'mode', failures=(p_state->>'failures')::smallint, level=(p_state->>'level')::smallint,
    recovery_stage=(p_state->>'recoveryStage')::smallint, next_probe_ms=(p_state->>'nextProbeAt')::bigint, reason=p_state->>'reason',
    owner_token=CASE WHEN p_release THEN NULL ELSE owner_token END,
    lease_until=CASE WHEN p_release THEN NULL ELSE lease_until END,
    attempt_budget=CASE WHEN p_release THEN 0 ELSE attempt_budget END,
    attempts=CASE WHEN p_release THEN 0 ELSE attempts END,
    last_http_status=CASE WHEN p_diagnostic THEN p_http_status ELSE last_http_status END,
    last_provider_code=CASE WHEN p_diagnostic THEN p_provider_code ELSE last_provider_code END,
    last_request_id=CASE WHEN p_diagnostic THEN p_request_id ELSE last_request_id END,
    updated_at=clock_timestamp()
  WHERE id=1 AND owner_token=p_token AND lease_until>clock_timestamp();
  RETURN FOUND;
END $$;

REVOKE ALL ON FUNCTION public.acquire_shalom_provider_circuit(bigint,integer,integer,boolean), public.reserve_shalom_provider_attempt(uuid,integer), public.save_shalom_provider_circuit(uuid,jsonb,boolean,boolean,integer,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.acquire_shalom_provider_circuit(bigint,integer,integer,boolean), public.reserve_shalom_provider_attempt(uuid,integer), public.save_shalom_provider_circuit(uuid,jsonb,boolean,boolean,integer,text,text) TO service_role;
