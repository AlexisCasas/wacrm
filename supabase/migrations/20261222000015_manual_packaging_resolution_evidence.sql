-- WACRM / Otras agencias: reject unverified "confirmed_sent" resolution
-- BEFORE writing a sent dispatch that violates its existing WAMID constraint.
-- Replaces ONLY the manual RPC; no Shalom, payments, OCR or transport changes.
-- Development migration: DO NOT apply before isolated PostgreSQL QA.
BEGIN;

CREATE OR REPLACE FUNCTION public.resolve_manual_packaging_dispatch(
  p_account uuid, p_actor uuid, p_dispatch uuid, p_resolution text,
  p_wamid text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  d public.order_manual_packaging_dispatches%ROWTYPE;
  v_wamid text := NULLIF(btrim(p_wamid),'');
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_resolution');
  END IF;

  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
  PERFORM public.order_logistics_lock(d.order_id);
  SELECT * INTO d FROM public.order_manual_packaging_dispatches
    WHERE account_id=p_account AND id=p_dispatch FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;

  IF d.resolution=p_resolution THEN
    RETURN jsonb_build_object('ok',true,'changed',false,'status',d.status);
  END IF;
  IF d.status<>'uncertain' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_uncertain');
  END IF;

  IF p_resolution='confirmed_sent' THEN
    -- The existing ledger CHECK requires nonempty WAMID for 'sent'.
    -- No identifier means unresolved: do not mark processed or alter the row.
    IF v_wamid IS NULL OR char_length(v_wamid)>200 OR v_wamid ~ '[[:cntrl:]]' THEN
      RETURN jsonb_build_object('ok',false,'reason','verified_wamid_required');
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.order_manual_carrier_packaging
      WHERE account_id=p_account AND order_id=d.order_id AND status='packing'
    ) THEN
      RETURN jsonb_build_object('ok',false,'reason','packaging_not_ready');
    END IF;

    UPDATE public.order_manual_packaging_dispatches
      SET status='sent', resolution=p_resolution, resolved_by=p_actor,
          resolved_at=clock_timestamp(), finished_at=clock_timestamp(),
          wamid=v_wamid, error_code=NULL
      WHERE id=d.id;
    UPDATE public.order_manual_carrier_packaging
      SET status='processed', updated_at=clock_timestamp()
      WHERE account_id=p_account AND order_id=d.order_id AND status='packing';
    IF NOT FOUND THEN RAISE EXCEPTION 'packaging_changed' USING ERRCODE='40001'; END IF;
  ELSE
    UPDATE public.order_manual_packaging_dispatches
      SET status='failed', resolution=p_resolution, resolved_by=p_actor,
          resolved_at=clock_timestamp(), finished_at=clock_timestamp()
      WHERE id=d.id;
  END IF;
  RETURN jsonb_build_object('ok',true,'changed',true,
    'status',CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END);
END;
$$;
ALTER FUNCTION public.resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_manual_packaging_dispatch(uuid,uuid,uuid,text,text)
  TO service_role;
COMMIT;
