-- WACRM / Other agencies: isolated packaging send outcome ledger.
-- This migration records outcomes only. It NEVER calls WhatsApp or alters
-- Shalom, payment, voucher, OCR, existing order_logistics or poller code.
-- Unapplied development migration; local QA is required before release.
BEGIN;

ALTER TABLE public.order_manual_carrier_packaging
  DROP CONSTRAINT IF EXISTS manual_carrier_packaging_status_check;
ALTER TABLE public.order_manual_carrier_packaging
  ADD CONSTRAINT manual_carrier_packaging_status_check
  CHECK (status IN ('packing', 'processed'));

-- Lock order before dispatch, matching the claim RPC ordering.
CREATE OR REPLACE FUNCTION public.mark_manual_packaging_dispatch_sending(
  p_account uuid, p_actor uuid, p_dispatch uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  d public.order_manual_packaging_dispatches%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',FALSE,'reason','not_found'); END IF;
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch FOR UPDATE;
  IF d.status <> 'claimed' THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','not_claimed','status',d.status);
  END IF;
  UPDATE public.order_manual_packaging_dispatches
    SET status='sending',sending_at=clock_timestamp() WHERE id=d.id;
  RETURN jsonb_build_object('ok',TRUE,'changed',TRUE,'status','sending');
END;
$$;
ALTER FUNCTION public.mark_manual_packaging_dispatch_sending(uuid,uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.mark_manual_packaging_dispatch_sending(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.mark_manual_packaging_dispatch_sending(uuid,uuid,uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.finish_manual_packaging_dispatch(
  p_account uuid, p_actor uuid, p_dispatch uuid, p_outcome text,
  p_wamid text DEFAULT NULL, p_message_row_id uuid DEFAULT NULL,
  p_error_code text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  d public.order_manual_packaging_dispatches%ROWTYPE;
  p public.order_manual_carrier_packaging%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  IF p_outcome NOT IN ('sent','failed','uncertain') OR p_outcome IS NULL THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','invalid_outcome');
  END IF;
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',FALSE,'reason','not_found'); END IF;
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch FOR UPDATE;
  IF d.status=p_outcome THEN
    RETURN jsonb_build_object('ok',TRUE,'changed',FALSE,'status',d.status);
  END IF;
  IF d.status NOT IN ('sending','claimed')
     OR (p_outcome IN ('sent','uncertain') AND d.status <> 'sending') THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','invalid_transition','status',d.status);
  END IF;
  IF p_outcome='sent' AND (p_wamid IS NULL OR btrim(p_wamid)='') THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','wamid_required');
  END IF;
  IF p_outcome<>'sent' AND (p_error_code IS NULL OR p_error_code !~ '^[a-z0-9_]{1,40}$') THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','invalid_error_code');
  END IF;
  SELECT * INTO p FROM public.order_manual_carrier_packaging
    WHERE account_id=p_account AND order_id=d.order_id FOR UPDATE;
  IF NOT FOUND OR p.status<>'packing' THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','not_packing');
  END IF;
  UPDATE public.order_manual_packaging_dispatches
    SET status=p_outcome, finished_at=clock_timestamp(),
        wamid=CASE WHEN p_outcome='sent' THEN p_wamid ELSE NULL END,
        message_row_id=CASE WHEN p_outcome='sent' THEN p_message_row_id ELSE NULL END,
        error_code=CASE WHEN p_outcome='sent' THEN NULL ELSE p_error_code END
    WHERE id=d.id;
  IF p_outcome='sent' THEN
    UPDATE public.order_manual_carrier_packaging
      SET status='processed',updated_at=clock_timestamp()
      WHERE account_id=p_account AND order_id=d.order_id AND status='packing';
  END IF;
  RETURN jsonb_build_object('ok',TRUE,'changed',TRUE,'status',p_outcome,
    'order_status',CASE WHEN p_outcome='sent' THEN 'processed' ELSE 'packing' END);
END;
$$;
ALTER FUNCTION public.finish_manual_packaging_dispatch(uuid,uuid,uuid,text,text,uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.finish_manual_packaging_dispatch(uuid,uuid,uuid,text,text,uuid,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.finish_manual_packaging_dispatch(uuid,uuid,uuid,text,text,uuid,text)
  TO service_role;

-- An uncertain dispatch cannot be retried until an authorized person checks
-- the conversation and explicitly resolves the result.
CREATE OR REPLACE FUNCTION public.resolve_manual_packaging_dispatch(
  p_account uuid, p_actor uuid, p_dispatch uuid, p_resolution text,
  p_wamid text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  d public.order_manual_packaging_dispatches%ROWTYPE;
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  IF p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') OR p_resolution IS NULL THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','invalid_resolution');
  END IF;
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',FALSE,'reason','not_found'); END IF;
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch FOR UPDATE;
  IF d.resolution=p_resolution THEN
    RETURN jsonb_build_object('ok',TRUE,'changed',FALSE,'status',d.status);
  END IF;
  IF d.status<>'uncertain' THEN
    RETURN jsonb_build_object('ok',FALSE,'reason','not_uncertain');
  END IF;
  IF p_resolution='confirmed_sent' THEN
    UPDATE public.order_manual_packaging_dispatches
      SET status='sent',resolution=p_resolution,resolved_by=p_actor,
          resolved_at=clock_timestamp(),finished_at=clock_timestamp(),
          wamid=COALESCE(NULLIF(btrim(p_wamid),''),wamid)
      WHERE id=d.id;
    UPDATE public.order_manual_carrier_packaging
      SET status='processed',updated_at=clock_timestamp()
      WHERE account_id=p_account AND order_id=d.order_id AND status='packing';
    IF NOT FOUND THEN RAISE EXCEPTION 'packaging_not_ready' USING ERRCODE='22023'; END IF;
  ELSE
    UPDATE public.order_manual_packaging_dispatches
      SET status='failed',resolution=p_resolution,resolved_by=p_actor,
          resolved_at=clock_timestamp(),finished_at=clock_timestamp()
      WHERE id=d.id;
  END IF;
  RETURN jsonb_build_object('ok',TRUE,'changed',TRUE,
    'status',CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END);
END;
$$;
ALTER FUNCTION public.resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text)
  TO service_role;

COMMIT;
