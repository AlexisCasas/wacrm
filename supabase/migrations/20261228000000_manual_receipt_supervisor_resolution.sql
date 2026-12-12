-- ============================================================
-- 20261228000000_manual_receipt_supervisor_resolution  (OLVA-RESOLUTION-01, Mejora 2)
--
-- Safe, supervised resolution of UNCERTAIN / orphan `sending` / abandoned `claimed` shipping-receipt sends of manual agencies (Olva and others).
-- Reuses the existing ledger (order_manual_carrier_receipt_dispatches), the existing three RPCs and the existing audit tables. No table is dropped,
-- no row is touched by this migration, nothing is resent: none of these functions calls WhatsApp.
--
--   * SUPERVISOR ONLY: resolve_manual_carrier_receipt_send, flag_stale_manual_receipt_for_review and cancel_abandoned_manual_receipt_claim now require
--     operational_role = 'supervisor' of the SAME account (logistics was admitted before). Same signatures, same grants (service_role only).
--   * EVIDENCE (decided by the database, never by the browser):
--       confirmed_sent      needs a persisted OUTBOUND document/image message of THIS order's conversation, created since the claim, whose wamid is
--                           the one given (and that Meta has not marked failed) -> level `verified`; OR the send core itself reported that Meta
--                           accepted the message but it could not be saved (error_code persist_failed) with a provider wamid -> `provider_reported`.
--       confirmed_not_sent  refused when a non-failed outbound document/image message exists since the claim (it may have been delivered), when the
--                           send core reported persist_failed (Meta accepted it), or before 10 minutes from the attempt (a late Meta answer);
--                           otherwise `no_trace` (or `provider_failed` when the webhook marked the candidate failed).
--     A mandatory reason (<= 500, no control characters, >= 10 characters) is stored with the evidence snapshot in the audit event.
--   * Idempotent and serialized exactly as before (order lock + row lock); the same resolution twice answers changed=false.
--   * A dispatch that is `sent` by the normal flow is never touched (resolution applies to `uncertain` only).
--   * manual_receipt_resolution_review: the read model of the supervisor screen (dispatch, document, actor, dates, evidence, history).
-- ============================================================
BEGIN;

ALTER TABLE public.order_manual_carrier_receipt_resolution_events ADD COLUMN IF NOT EXISTS evidence JSONB;

-- 1. Supervisor of the account (after the existing actor check: flag on, logistics|supervisor, agent+) --------------------------------------
CREATE OR REPLACE FUNCTION public.order_logistics_require_supervisor(p_account UUID, p_actor UUID)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_name TEXT;
BEGIN
  v_name := public.order_logistics_actor(p_account, p_actor);
  IF NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_actor AND p.account_id = p_account AND p.operational_role = 'supervisor') THEN
    RAISE EXCEPTION 'forbidden' USING ERRCODE = '42501';
  END IF;
  RETURN v_name;
END;
$$;
ALTER FUNCTION public.order_logistics_require_supervisor(UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_logistics_require_supervisor(UUID, UUID) FROM PUBLIC, anon, authenticated, service_role;

-- 2. Evidence snapshot of one dispatch (internal) ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.manual_receipt_dispatch_evidence(p_account UUID, p_order UUID, p_dispatch UUID, p_wamid TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  d public.order_manual_carrier_receipt_dispatches%ROWTYPE;
  v_conv UUID;
  v_cands JSONB;
  v_match RECORD;
BEGIN
  SELECT * INTO d FROM public.order_manual_carrier_receipt_dispatches x WHERE x.id = p_dispatch AND x.account_id = p_account AND x.order_id = p_order;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT c.conversation_id INTO v_conv FROM public.order_confirmations c WHERE c.id = p_order AND c.account_id = p_account;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('message_id', m.id, 'wamid', m.message_id, 'status', m.status, 'content_type', m.content_type, 'created_at', m.created_at) ORDER BY m.created_at), '[]'::jsonb)
    INTO v_cands
    FROM (
      SELECT x.* FROM public.messages x
       WHERE x.conversation_id = v_conv AND x.sender_type IN ('agent', 'bot') AND x.content_type IN ('document', 'image')
         AND x.created_at >= d.claimed_at - interval '1 minute'
         -- a message already accounted for by ANOTHER dispatch (a different receipt sent meanwhile) is not evidence about this one
         AND NOT EXISTS (SELECT 1 FROM public.order_manual_carrier_receipt_dispatches y
                          WHERE y.account_id = p_account AND y.id <> p_dispatch AND y.status = 'sent'
                            AND (y.wamid = x.message_id OR y.message_row_id = x.id))
       ORDER BY x.created_at LIMIT 10
    ) m;

  SELECT m.id, m.status INTO v_match
    FROM public.messages m
   WHERE p_wamid IS NOT NULL AND m.conversation_id = v_conv AND m.message_id = p_wamid AND m.sender_type IN ('agent', 'bot')
     AND m.content_type IN ('document', 'image') AND m.created_at >= d.claimed_at - interval '1 minute'
   LIMIT 1;

  RETURN jsonb_build_object(
    'dispatch_status', d.status,
    'error_code', d.error_code,
    'attempt_at', COALESCE(d.sending_at, d.claimed_at),
    'age_seconds', GREATEST(0, floor(extract(epoch FROM (clock_timestamp() - COALESCE(d.sending_at, d.claimed_at)))))::int,
    'provider_accepted', d.error_code = 'persist_failed',
    'candidate_messages', v_cands,
    'candidate_count', jsonb_array_length(v_cands),
    'live_candidate_count', (SELECT count(*) FROM jsonb_array_elements(v_cands) e WHERE COALESCE(e->>'status', '') <> 'failed'),
    'wamid_matched', v_match.id IS NOT NULL,
    'wamid_matched_message_id', v_match.id,
    'wamid_matched_status', v_match.status
  );
END;
$$;
ALTER FUNCTION public.manual_receipt_dispatch_evidence(UUID, UUID, UUID, TEXT) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.manual_receipt_dispatch_evidence(UUID, UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;

-- 3. resolve: SUPERVISOR + evidence ---------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.resolve_manual_carrier_receipt_send(
 p_account uuid, p_actor uuid, p_order uuid, p_dispatch uuid,
 p_resolution text, p_reason text, p_wamid text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
 v_reason text := NULLIF(btrim(p_reason),'');
 v_wamid text := NULLIF(btrim(p_wamid),'');
 v_ev jsonb;
 v_level text;
BEGIN
 PERFORM public.order_logistics_require_supervisor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_resolution');
 END IF;
 IF v_reason IS NULL OR char_length(v_reason)>500 OR char_length(v_reason)<10 OR v_reason ~ '[[:cntrl:]]' THEN
  RETURN jsonb_build_object('ok',false,'reason','reason_required');
 END IF;
 IF p_resolution='confirmed_sent' AND (v_wamid IS NULL OR char_length(v_wamid)>200) THEN
  RETURN jsonb_build_object('ok',false,'reason','wamid_required');
 END IF;
 PERFORM public.order_logistics_lock(p_order);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE id=p_dispatch AND account_id=p_account AND order_id=p_order FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 IF v_row.resolution=p_resolution THEN
  RETURN jsonb_build_object('ok',true,'changed',false,'status',v_row.status);
 END IF;
 IF v_row.status<>'uncertain' THEN
  RETURN jsonb_build_object('ok',false,'reason','not_uncertain','status',v_row.status);
 END IF;

 v_ev := public.manual_receipt_dispatch_evidence(p_account,p_order,p_dispatch,v_wamid);
 IF p_resolution='confirmed_sent' THEN
  IF (v_ev->>'wamid_matched')::boolean THEN
   IF v_ev->>'wamid_matched_status' = 'failed' THEN
    RETURN jsonb_build_object('ok',false,'reason','evidence_contradicts','detail','message_marked_failed');
   END IF;
   v_level := 'verified';
  ELSIF (v_ev->>'provider_accepted')::boolean AND v_wamid ~ '^wamid\.[A-Za-z0-9+/=_.-]{8,}$' THEN
   v_level := 'provider_reported';
  ELSE
   RETURN jsonb_build_object('ok',false,'reason','evidence_insufficient');
  END IF;
 ELSE
  IF (v_ev->>'provider_accepted')::boolean THEN
   RETURN jsonb_build_object('ok',false,'reason','evidence_contradicts','detail','provider_accepted');
  END IF;
  IF (v_ev->>'live_candidate_count')::int > 0 THEN
   RETURN jsonb_build_object('ok',false,'reason','evidence_contradicts','detail','message_found');
  END IF;
  IF (v_ev->>'age_seconds')::int < 600 THEN
   RETURN jsonb_build_object('ok',false,'reason','too_recent','wait_seconds',600-(v_ev->>'age_seconds')::int);
  END IF;
  v_level := CASE WHEN (v_ev->>'candidate_count')::int > 0 THEN 'provider_failed' ELSE 'no_trace' END;
 END IF;

 BEGIN
  UPDATE public.order_manual_carrier_receipt_dispatches
  SET status=CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END,
      resolution=p_resolution, resolved_by=p_actor, resolved_at=clock_timestamp(),
      finished_at=clock_timestamp(),
      wamid=CASE WHEN p_resolution='confirmed_sent' THEN v_wamid ELSE NULL END,
      message_row_id=CASE WHEN p_resolution='confirmed_sent' THEN (v_ev->>'wamid_matched_message_id')::uuid ELSE message_row_id END,
      error_code=CASE WHEN p_resolution='confirmed_not_sent' THEN 'confirmed_not_sent' ELSE NULL END
  WHERE id=v_row.id;
 EXCEPTION WHEN unique_violation THEN
  RETURN jsonb_build_object('ok',false,'reason','wamid_in_use');
 END;
 -- Separate audit record: do not overwrite human resolution reason or include PII. The evidence snapshot is what the database saw.
 INSERT INTO public.order_manual_carrier_receipt_resolution_events
 (account_id,order_id,dispatch_id,actor_user_id,resolution,reason,evidence)
 VALUES (p_account,p_order,p_dispatch,p_actor,p_resolution,v_reason,
   jsonb_build_object('level',v_level,'dispatch_status_before','uncertain','error_code_before',v_row.error_code,'age_seconds',v_ev->'age_seconds',
     'candidate_count',v_ev->'candidate_count','wamid_matched',v_ev->'wamid_matched','provider_accepted',v_ev->'provider_accepted'));
 RETURN jsonb_build_object('ok',true,'changed',true,'status',CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END,'evidence_level',v_level);
END;
$$;
ALTER FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text) TO service_role;

-- 4. flag stale `sending` -> uncertain (review only): SUPERVISOR ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.flag_stale_manual_receipt_for_review(
  p_account uuid,
  p_actor uuid,
  p_order uuid,
  p_dispatch uuid,
  p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
  v_reason text := NULLIF(btrim(p_reason),'');
BEGIN
  PERFORM public.order_logistics_require_supervisor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF v_reason IS NULL OR char_length(v_reason)>500 OR char_length(v_reason)<10 OR v_reason ~ '[[:cntrl:]]' THEN
    RETURN jsonb_build_object('ok',false,'reason','reason_required');
  END IF;
  PERFORM public.order_logistics_lock(p_order);
  SELECT * INTO v_row
    FROM public.order_manual_carrier_receipt_dispatches
   WHERE account_id=p_account AND order_id=p_order AND id=p_dispatch
   FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
  IF v_row.status='uncertain' AND EXISTS (
    SELECT 1 FROM public.order_manual_receipt_interruption_events e
     WHERE e.account_id=p_account AND e.order_id=p_order AND e.dispatch_id=p_dispatch
  ) THEN
    RETURN jsonb_build_object('ok',true,'changed',false,'status','uncertain');
  END IF;
  IF v_row.status<>'sending' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_sending','status',v_row.status);
  END IF;
  -- Five minutes is only a review eligibility threshold, NOT proof of delivery.
  IF v_row.sending_at IS NULL OR v_row.sending_at > clock_timestamp()-interval '5 minutes' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_stale');
  END IF;
  UPDATE public.order_manual_carrier_receipt_dispatches
     SET status='uncertain', error_code='interrupted_send',
         finished_at=clock_timestamp()
   WHERE id=v_row.id;
  INSERT INTO public.order_manual_receipt_interruption_events
    (account_id,order_id,dispatch_id,actor_user_id,prior_status,new_status,reason)
  VALUES (p_account,p_order,p_dispatch,p_actor,'sending','uncertain',v_reason);
  RETURN jsonb_build_object('ok',true,'changed',true,'status','uncertain');
END;
$$;
ALTER FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text) TO service_role;

-- 5. cancel an abandoned PRE-send claim: SUPERVISOR -----------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cancel_abandoned_manual_receipt_claim(
 p_account uuid,p_actor uuid,p_order uuid,p_dispatch uuid,p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
 v_reason text := NULLIF(btrim(p_reason),'');
BEGIN
 PERFORM public.order_logistics_require_supervisor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF v_reason IS NULL OR char_length(v_reason)>500 OR char_length(v_reason)<10 OR v_reason ~ '[[:cntrl:]]' THEN
   RETURN jsonb_build_object('ok',false,'reason','reason_required');
 END IF;
 PERFORM public.order_logistics_lock(p_order);
 SELECT * INTO v_row FROM public.order_manual_carrier_receipt_dispatches
  WHERE account_id=p_account AND order_id=p_order AND id=p_dispatch FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 IF v_row.status='failed' AND v_row.error_code='abandoned_claim'
   AND EXISTS (SELECT 1 FROM public.order_manual_receipt_claim_cancellations
     WHERE account_id=p_account AND dispatch_id=p_dispatch) THEN
   RETURN jsonb_build_object('ok',true,'changed',false,'status','failed');
 END IF;
 IF v_row.status<>'claimed' THEN
   RETURN jsonb_build_object('ok',false,'reason','not_claimed','status',v_row.status);
 END IF;
 IF v_row.claimed_at > clock_timestamp()-interval '5 minutes' THEN
   RETURN jsonb_build_object('ok',false,'reason','not_stale');
 END IF;
 UPDATE public.order_manual_carrier_receipt_dispatches
   SET status='failed',error_code='abandoned_claim',finished_at=clock_timestamp()
 WHERE id=v_row.id AND status='claimed';
 IF NOT FOUND THEN
   RETURN jsonb_build_object('ok',false,'reason','claim_changed');
 END IF;
 INSERT INTO public.order_manual_receipt_claim_cancellations
  (account_id,order_id,dispatch_id,actor_user_id,reason)
 VALUES(p_account,p_order,p_dispatch,p_actor,v_reason);
 RETURN jsonb_build_object('ok',true,'changed',true,'status','failed');
END;
$$;
ALTER FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text) TO service_role;

-- 6. Read model of the supervisor screen -----------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.manual_receipt_resolution_review(p_account UUID, p_actor UUID, p_order UUID, p_document UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_doc RECORD;
  v_items JSONB;
BEGIN
  PERFORM public.order_logistics_require_supervisor(p_account, p_actor);
  PERFORM public.order_logistics_require_order(p_account, p_order);
  SELECT d.id, d.original_filename, d.mime_type, d.created_at INTO v_doc
    FROM public.order_manual_carrier_documents d WHERE d.id = p_document AND d.account_id = p_account AND d.order_id = p_order;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'not_found'); END IF;

  SELECT COALESCE(jsonb_agg(item ORDER BY (item->>'claimed_at') DESC), '[]'::jsonb) INTO v_items FROM (
    SELECT jsonb_build_object(
      'dispatch_id', x.id, 'status', x.status, 'error_code', x.error_code, 'resolution', x.resolution, 'wamid', x.wamid,
      'claimed_at', x.claimed_at, 'sending_at', x.sending_at, 'finished_at', x.finished_at, 'resolved_at', x.resolved_at,
      'actor_name', COALESCE(NULLIF(btrim(pa.full_name), ''), NULLIF(btrim(pa.email), ''), 'unknown'),
      'resolved_by_name', COALESCE(NULLIF(btrim(pr.full_name), ''), NULLIF(btrim(pr.email), ''), NULL),
      'evidence', public.manual_receipt_dispatch_evidence(p_account, p_order, x.id, NULL),
      'can_flag_interrupted', x.status = 'sending' AND x.sending_at IS NOT NULL AND x.sending_at <= clock_timestamp() - interval '5 minutes',
      'can_cancel_claim', x.status = 'claimed' AND x.claimed_at <= clock_timestamp() - interval '5 minutes',
      'can_resolve', x.status = 'uncertain',
      'history', (
        SELECT COALESCE(jsonb_agg(h ORDER BY (h->>'at')), '[]'::jsonb) FROM (
          SELECT jsonb_build_object('type', 'resolved', 'at', e.created_at, 'resolution', e.resolution, 'reason', e.reason, 'evidence', e.evidence,
                 'actor_name', COALESCE(NULLIF(btrim(p1.full_name), ''), NULLIF(btrim(p1.email), ''), 'unknown')) AS h
            FROM public.order_manual_carrier_receipt_resolution_events e LEFT JOIN public.profiles p1 ON p1.user_id = e.actor_user_id
           WHERE e.account_id = p_account AND e.dispatch_id = x.id
          UNION ALL
          SELECT jsonb_build_object('type', 'flagged_interrupted', 'at', e.created_at, 'reason', e.reason,
                 'actor_name', COALESCE(NULLIF(btrim(p2.full_name), ''), NULLIF(btrim(p2.email), ''), 'unknown'))
            FROM public.order_manual_receipt_interruption_events e LEFT JOIN public.profiles p2 ON p2.user_id = e.actor_user_id
           WHERE e.account_id = p_account AND e.dispatch_id = x.id
          UNION ALL
          SELECT jsonb_build_object('type', 'claim_cancelled', 'at', e.created_at, 'reason', e.reason,
                 'actor_name', COALESCE(NULLIF(btrim(p3.full_name), ''), NULLIF(btrim(p3.email), ''), 'unknown'))
            FROM public.order_manual_receipt_claim_cancellations e LEFT JOIN public.profiles p3 ON p3.user_id = e.actor_user_id
           WHERE e.account_id = p_account AND e.dispatch_id = x.id
        ) hh
      )
    ) AS item
    FROM public.order_manual_carrier_receipt_dispatches x
    LEFT JOIN public.profiles pa ON pa.user_id = x.actor_user_id
    LEFT JOIN public.profiles pr ON pr.user_id = x.resolved_by
    WHERE x.account_id = p_account AND x.order_id = p_order AND x.document_id = p_document
      AND (x.status IN ('claimed', 'sending', 'uncertain') OR x.resolution IS NOT NULL OR x.error_code IN ('interrupted_send', 'abandoned_claim'))
    ORDER BY x.claimed_at DESC LIMIT 10
  ) q;

  RETURN jsonb_build_object('ok', true, 'order_id', p_order,
    'document', jsonb_build_object('id', v_doc.id, 'original_filename', v_doc.original_filename, 'mime_type', v_doc.mime_type, 'created_at', v_doc.created_at),
    'dispatches', v_items);
END;
$$;
ALTER FUNCTION public.manual_receipt_resolution_review(UUID, UUID, UUID, UUID) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.manual_receipt_resolution_review(UUID, UUID, UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.manual_receipt_resolution_review(UUID, UUID, UUID, UUID) TO service_role;

COMMIT;
