-- F3-NR-02: isolated case opener; STAGED ONLY / disabled by default.
-- Requires the management DRAFT tables and preexisting Shalom evaluator.
-- Only updates the NEW non_pickup_cases and non_pickup_case_events tables.
CREATE OR REPLACE FUNCTION public.open_non_pickup_case(
  p_account UUID, p_actor UUID, p_order UUID, p_reason TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_area TEXT;
  v_eval RECORD;
  v_existing public.non_pickup_cases%ROWTYPE;
  v_case UUID;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_today DATE := (now() AT TIME ZONE 'America/Lima')::date;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_order IS NULL
     OR v_reason IS NULL OR length(v_reason) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- Privileged RPC must recheck identity/area and the per-account feature flag.
  PERFORM public.order_logistics_actor(p_account, p_actor);
  SELECT operational_role::text INTO v_area
    FROM public.profiles WHERE account_id = p_account AND user_id = p_actor;
  IF v_area IS NULL OR v_area NOT IN ('logistics', 'supervisor')
     OR NOT COALESCE((SELECT enabled FROM public.non_pickup_case_settings
                      WHERE account_id = p_account), FALSE) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;

  -- Serialize case creation by (account, order) to avoid duplicate episodes.
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'non_pickup_open:' || p_account::text || ':' || p_order::text, 0));

  SELECT e.order_id, e.identifier_version, e.destination_episode,
         e.arrival_date, e.date_basis, e.outcome
    INTO v_eval
  FROM public.shalom_no_pickup_evaluate(p_account, 16, now()) e
  WHERE e.order_id = p_order
  LIMIT 1;
  -- A missing evaluation has no initialized record; reject before reading fields.
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_eligible');
  END IF;
  IF v_eval.outcome NOT IN ('eligible', 'not_due')
     OR v_eval.date_basis NOT IN ('calendar_date', 'zoned_timestamp')
     OR v_eval.arrival_date IS NULL OR v_eval.arrival_date > v_today
     OR (v_today - v_eval.arrival_date) < 20
     OR v_eval.identifier_version IS NULL OR v_eval.destination_episode IS NULL THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'not_eligible');
  END IF;

  SELECT * INTO v_existing FROM public.non_pickup_cases
   WHERE account_id = p_account AND order_id = p_order
     AND identifier_version = v_eval.identifier_version
     AND destination_episode = v_eval.destination_episode;
  IF FOUND THEN
    -- Current episode is idempotent, including already resolved cases.
    RETURN jsonb_build_object('ok', TRUE, 'created', FALSE,
      'case_id', v_existing.id, 'row_version', v_existing.row_version);
  END IF;
  -- An older active guide must be resolved explicitly, never overwritten.
  IF EXISTS (
    SELECT 1 FROM public.non_pickup_cases
     WHERE account_id = p_account AND order_id = p_order
       AND management_status <> 'resolved'
  ) THEN
    RETURN jsonb_build_object('ok', FALSE, 'reason', 'older_open_episode');
  END IF;

  INSERT INTO public.non_pickup_cases(
    account_id, order_id, identifier_version, destination_episode,
    arrival_date, arrival_basis, management_status
  ) VALUES (
    p_account, p_order, v_eval.identifier_version, v_eval.destination_episode,
    v_eval.arrival_date, v_eval.date_basis, 'in_review'
  ) RETURNING id INTO v_case;
  INSERT INTO public.non_pickup_case_events(
    account_id, case_id, version, action, from_status, to_status,
    actor_user_id, actor_area, reason
  ) VALUES (
    p_account, v_case, 1, 'opened', NULL, 'in_review',
    p_actor, v_area, v_reason
  );
  RETURN jsonb_build_object('ok', TRUE, 'created', TRUE,
    'case_id', v_case, 'row_version', 1);
END;
$$;
ALTER FUNCTION public.open_non_pickup_case(UUID,UUID,UUID,TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.open_non_pickup_case(UUID,UUID,UUID,TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.open_non_pickup_case(UUID,UUID,UUID,TEXT)
  TO service_role;
