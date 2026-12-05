-- NR-02 STAGED ONLY. Executed solely in disposable QA transaction, rolled back.
-- No migration, no API route, no flag activation, no deploy.
-- This RPC modifies ONLY the new non_pickup_cases/events/requests tables.
-- Physical receipt finalization is intentionally closed until verified against
-- an approved, account-owned physical evidence source.
CREATE OR REPLACE FUNCTION public.apply_non_pickup_case_action(
  p_account UUID, p_actor UUID, p_case UUID, p_request_key TEXT,
  p_expected_version INTEGER, p_action TEXT, p_reason TEXT,
  p_physical_receipt UUID DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_name TEXT;
  v_area TEXT;
  v_case public.non_pickup_cases%ROWTYPE;
  v_request public.non_pickup_case_requests%ROWTYPE;
  v_hash TEXT;
  v_to TEXT;
  v_reason TEXT := NULLIF(btrim(p_reason), '');
  v_next INTEGER;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_case IS NULL OR p_request_key IS NULL
     OR p_request_key !~ '^[a-zA-Z0-9_-]{8,100}$'
     OR p_expected_version IS NULL OR p_expected_version < 1
     OR v_reason IS NULL OR char_length(v_reason) > 500
     OR p_action IS NULL OR p_action NOT IN (
       'mark_offered','refer','start_return','confirm_return','resolve','reopen'
     )
     OR (p_action <> 'confirm_return' AND p_physical_receipt IS NOT NULL)
  THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;

  -- Validate the session-derived actor AGAIN in Postgres; no browser grant.
  v_actor_name := public.order_logistics_actor(p_account, p_actor);
  SELECT operational_role::text INTO v_area FROM public.profiles
   WHERE account_id = p_account AND user_id = p_actor;
  IF v_area NOT IN ('logistics','supervisor') OR
     NOT COALESCE((SELECT enabled FROM public.non_pickup_case_settings WHERE account_id = p_account),FALSE)
  THEN
    RAISE EXCEPTION 'feature_disabled' USING ERRCODE = '42501';
  END IF;

  -- Any uuid alone is insufficient to "confirm" physical evidence. A
  -- separate verified receipt source and business approval are required.
  IF p_action = 'confirm_return' THEN
    RAISE EXCEPTION 'physical_evidence_verification_not_ready' USING ERRCODE = '42501';
  END IF;

  -- Native PostgreSQL sha256(bytea), independent from pgcrypto schema/search_path.
  v_hash := encode(sha256(convert_to(
    jsonb_build_array(p_account,p_actor,p_case,p_expected_version,p_action,v_reason,p_physical_receipt)::text,
    'UTF8'
  )), 'hex');
  PERFORM pg_advisory_xact_lock(hashtextextended('non_pickup_request:' || p_account::text || ':' || p_request_key,0));
  SELECT * INTO v_request FROM public.non_pickup_case_requests
   WHERE account_id = p_account AND request_key = p_request_key;
  IF FOUND THEN
    IF v_request.payload_hash <> v_hash OR v_request.actor_user_id <> p_actor THEN
      RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('ok', TRUE, 'changed', FALSE, 'replayed', TRUE,
                              'case_id', v_request.case_id,'row_version',v_request.result_version);
  END IF;

  SELECT * INTO v_case FROM public.non_pickup_cases
   WHERE account_id = p_account AND id = p_case FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501'; END IF;
  IF p_expected_version <> v_case.row_version THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','stale_version','row_version',v_case.row_version);
  END IF;

  v_to := CASE p_action
    WHEN 'mark_offered' THEN 'offered'
    WHEN 'refer' THEN 'referred'
    WHEN 'start_return' THEN 'in_return'
    WHEN 'resolve' THEN 'resolved'
    WHEN 'reopen' THEN 'in_review'
    ELSE NULL END;
  IF p_action = 'reopen' AND v_area <> 'supervisor' THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','supervisor_required','row_version',v_case.row_version);
  END IF;
  IF p_action = 'reopen' AND v_case.management_status <> 'resolved'
     OR p_action <> 'reopen' AND (
       v_case.management_status = 'resolved'
       OR (v_case.management_status = 'returned' AND p_action <> 'resolve')
       OR v_case.management_status = 'in_return'
       OR v_case.management_status = v_to
     )
  THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','invalid_transition','row_version',v_case.row_version);
  END IF;

  v_next := v_case.row_version + 1;
  UPDATE public.non_pickup_cases SET management_status = v_to, row_version = v_next,
    updated_at = clock_timestamp(),
    resolved_at = CASE WHEN v_to = 'resolved' THEN clock_timestamp() ELSE NULL END
   WHERE id = p_case AND account_id = p_account;
  INSERT INTO public.non_pickup_case_events
    (account_id,case_id,version,action,from_status,to_status,actor_user_id,actor_area,reason)
  VALUES
    (p_account,p_case,v_next,p_action,v_case.management_status,v_to,p_actor,v_area,v_reason);
  INSERT INTO public.non_pickup_case_requests
    (account_id,request_key,case_id,action,actor_user_id,expected_version,payload_hash,result_version)
  VALUES
    (p_account,p_request_key,p_case,p_action,p_actor,p_expected_version,v_hash,v_next);
  RETURN jsonb_build_object('ok',TRUE,'changed',TRUE,'replayed',FALSE,
                            'case_id',p_case,'status',v_to,'row_version',v_next);
END
$$;
ALTER FUNCTION public.apply_non_pickup_case_action(UUID,UUID,UUID,TEXT,INTEGER,TEXT,TEXT,UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.apply_non_pickup_case_action(UUID,UUID,UUID,TEXT,INTEGER,TEXT,TEXT,UUID)
 FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_non_pickup_case_action(UUID,UUID,UUID,TEXT,INTEGER,TEXT,TEXT,UUID)
 TO service_role;
