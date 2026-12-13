-- Reconciliation with production (RELEASE-06A). Installed in production on 2026-12-10 and, until now, kept only on the server:
-- the account owner may also authorize a historical incorporation. Grants and every other check stay (CREATE OR REPLACE).

CREATE OR REPLACE FUNCTION public.incorporate_logistics_history(
  p_account UUID, p_actor UUID, p_items JSONB, p_manifest_sha256 TEXT, p_note TEXT, p_limit INTEGER DEFAULT 50, p_now TIMESTAMPTZ DEFAULT now()
) RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
SET lock_timeout = '5s'
SET statement_timeout = '30s'
AS $$
DECLARE
  a RECORD;
  v_batch UUID;
  v_count INTEGER;
  v_created INTEGER := 0;
  v_registered INTEGER := 0;
  v_stale INTEGER := 0;
  v_more BOOLEAN := FALSE;
  r RECORD;
BEGIN
  SELECT * INTO a FROM public.logistics_incidents_actor(p_account, p_actor);
  -- the account owner may authorize too, keeping their operational area (logistics_incidents_actor already required logistics|supervisor)
  IF a.actor_role IS DISTINCT FROM 'supervisor'
     AND NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_actor AND p.account_id = p_account AND p.account_role = 'owner') THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 OR p_now IS NULL OR NULLIF(btrim(p_note), '') IS NULL
     OR p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  v_count := jsonb_array_length(p_items);
  IF v_count < 1 OR v_count > 2000 THEN
    RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023';
  END IF;
  IF p_manifest_sha256 IS DISTINCT FROM public.logistics_history_manifest_sha256(p_items) THEN
    RAISE EXCEPTION 'manifest_mismatch' USING ERRCODE = '22023';
  END IF;

  PERFORM public.logistics_history_lock(p_account);
  INSERT INTO public.logistics_history_batches (account_id, manifest_sha256, item_count, authorization_note, authorized_by)
  VALUES (p_account, p_manifest_sha256, v_count, btrim(p_note), p_actor)
  ON CONFLICT (account_id, manifest_sha256) DO NOTHING;
  SELECT id INTO v_batch FROM public.logistics_history_batches b WHERE b.account_id = p_account AND b.manifest_sha256 = p_manifest_sha256;

  FOR r IN
    WITH wanted AS (
      SELECT DISTINCT x ->> 'type_code' AS type_code, x ->> 'subject_kind' AS subject_kind, (x ->> 'subject_id')::uuid AS subject_id,
             COALESCE(x ->> 'cause_key', '') AS cause_key
        FROM jsonb_array_elements(p_items) x
    ), live AS MATERIALIZED (
      SELECT * FROM public.logistics_history_findings(p_account, p_now) f
       WHERE f.incorporable AND f.classification IN ('confirmed_pending', 'investigate')
    )
    SELECT w.*, to_jsonb(l) AS finding,
           public.logistics_history_registered(p_account, w.type_code, w.subject_kind, w.subject_id, w.cause_key) AS registered
      FROM wanted w
      LEFT JOIN live l ON l.type_code = w.type_code AND l.subject_kind = w.subject_kind AND l.subject_id = w.subject_id AND l.cause_key = w.cause_key
     ORDER BY w.type_code, w.subject_id, w.cause_key
  LOOP
    IF r.registered THEN
      v_registered := v_registered + 1;
    ELSIF r.finding IS NULL THEN
      v_stale := v_stale + 1;
    ELSIF v_created >= p_limit THEN
      v_more := TRUE;
    ELSE
      PERFORM public.logistics_incidents_cause_lock(p_account, r.type_code, r.subject_kind, r.subject_id, r.cause_key);
      -- checked again under the same lock a person takes when creating or reopening by hand
      IF public.logistics_history_registered(p_account, r.type_code, r.subject_kind, r.subject_id, r.cause_key) THEN
        v_registered := v_registered + 1;
      ELSE
        PERFORM public.logistics_history_register(p_account, v_batch, 'historical', r.finding, p_actor, a.actor_name, a.actor_role, p_now);
        v_created := v_created + 1;
      END IF;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('ok', TRUE, 'batch_id', v_batch, 'items', v_count, 'created', v_created,
                            'already_registered', v_registered, 'no_longer_pending', v_stale, 'has_more', v_more);
END; $$;
