-- F3-03B candidate only: append immutable human observations, no authorization.
-- Must be applied in the same QA transaction as late_cancellation_review_notes_DRAFT.sql.
-- Uses session-derived IDs in server service and revalidates account/actor here.
CREATE OR REPLACE FUNCTION public.record_late_cancellation_review_note(
  p_account UUID, p_actor UUID, p_request UUID, p_request_key TEXT,
  p_kind TEXT, p_note TEXT
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor RECORD;
  v_kind TEXT := btrim(p_kind);
  v_note TEXT := NULLIF(btrim(p_note), '');
  v_existing public.late_cancellation_review_notes%ROWTYPE;
  v_id UUID;
BEGIN
  IF p_account IS NULL OR p_actor IS NULL OR p_request IS NULL
     OR p_request_key IS NULL OR p_request_key !~ '^[A-Za-z0-9_-]{8,100}$'
     OR v_kind IS NULL OR v_kind NOT IN
       ('observation','financial_followup','physical_followup','needs_clarification')
     OR v_note IS NULL OR length(v_note) > 500 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  -- Deny before acquiring a lock or revealing whether a request exists.
  SELECT * INTO v_actor FROM public.logistics_incidents_actor(p_account,p_actor);
  IF v_actor.actor_role IS NULL OR v_actor.actor_role NOT IN ('logistics','supervisor')
    OR NOT COALESCE((SELECT requests_enabled FROM public.late_cancellation_settings
                     WHERE account_id = p_account),FALSE) THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF NOT EXISTS(
    SELECT 1 FROM public.late_cancellation_requests
    WHERE account_id=p_account AND id=p_request
  ) THEN
    RAISE EXCEPTION 'not_found' USING ERRCODE = '42501';
  END IF;
  -- Atomic duplicate detection; same key with changed payload is an error.
  PERFORM pg_advisory_xact_lock(hashtextextended(
    'late_review_note:'||p_account::text||':'||p_request::text||':'||p_request_key,0));
  SELECT * INTO v_existing FROM public.late_cancellation_review_notes
    WHERE account_id=p_account AND request_id=p_request AND request_key=p_request_key;
  IF FOUND THEN
    IF v_existing.actor_user_id IS DISTINCT FROM p_actor
      OR v_existing.note_kind IS DISTINCT FROM v_kind
      OR v_existing.note IS DISTINCT FROM v_note THEN
      RAISE EXCEPTION 'request_key_conflict' USING ERRCODE = '22023';
    END IF;
    RETURN jsonb_build_object('ok',true,'created',false,'replayed',true,'note_id',v_existing.id);
  END IF;
  INSERT INTO public.late_cancellation_review_notes (
    account_id,request_id,actor_user_id,actor_area,note_kind,note,request_key
  ) VALUES (p_account,p_request,p_actor,v_actor.actor_role,v_kind,v_note,p_request_key)
  RETURNING id INTO v_id;
  RETURN jsonb_build_object('ok',true,'created',true,'replayed',false,'note_id',v_id);
END;
$$;
ALTER FUNCTION public.record_late_cancellation_review_note(UUID,UUID,UUID,TEXT,TEXT,TEXT)
  OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_late_cancellation_review_note(UUID,UUID,UUID,TEXT,TEXT,TEXT)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_late_cancellation_review_note(UUID,UUID,UUID,TEXT,TEXT,TEXT)
  TO service_role;
