-- OLVA ONLY: reconcile an accepted transport receipt with Meta's later
-- failed delivery. No edits to the general WhatsApp webhook, Shalom or payments.
BEGIN;

CREATE OR REPLACE FUNCTION public.olva_receipt_sync_failed_message()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  UPDATE public.order_manual_carrier_receipt_dispatches d
     SET status='failed', error_code='meta_delivery_failed'
   WHERE d.account_id=(SELECT c.account_id FROM public.conversations c WHERE c.id=NEW.conversation_id)
     AND (d.message_row_id=NEW.id OR d.wamid=NEW.message_id)
     AND d.status='sent';
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.olva_receipt_sync_failed_message() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.olva_receipt_sync_failed_message() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS olva_receipt_failed_message ON public.messages;
CREATE TRIGGER olva_receipt_failed_message
AFTER INSERT OR UPDATE OF status ON public.messages
FOR EACH ROW WHEN (NEW.status='failed')
EXECUTE FUNCTION public.olva_receipt_sync_failed_message();

-- A failure could arrive before the HTTP send response is saved.
CREATE OR REPLACE FUNCTION public.olva_receipt_prevent_false_sent()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
BEGIN
  IF NEW.status='sent' AND NEW.message_row_id IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.messages m
     JOIN public.conversations c ON c.id=m.conversation_id
     WHERE m.id=NEW.message_row_id AND c.account_id=NEW.account_id
       AND m.status='failed'
  ) THEN
    NEW.status := 'failed';
    NEW.error_code := 'meta_delivery_failed';
  END IF;
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.olva_receipt_prevent_false_sent() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.olva_receipt_prevent_false_sent() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS olva_receipt_prevent_false_sent ON public.order_manual_carrier_receipt_dispatches;
CREATE TRIGGER olva_receipt_prevent_false_sent
BEFORE INSERT OR UPDATE OF status ON public.order_manual_carrier_receipt_dispatches
FOR EACH ROW WHEN (NEW.status='sent')
EXECUTE FUNCTION public.olva_receipt_prevent_false_sent();

-- Repair the already-rejected receipts on installation, without changing
-- order statuses or deleting the original audit/WAMID. An affected order that
-- was already Processed requires separate supervised review.
UPDATE public.order_manual_carrier_receipt_dispatches d
   SET status='failed', error_code='meta_delivery_failed'
  FROM public.messages m
  JOIN public.conversations c ON c.id=m.conversation_id
 WHERE d.account_id=c.account_id
   AND (d.message_row_id=m.id OR d.wamid=m.message_id)
   AND d.status='sent' AND m.status='failed';

-- Preserve the historic manual status RPC and existing Shalom guards, but
-- require a delivered/read receipt (or audited supervised confirmation).
CREATE OR REPLACE FUNCTION public.transition_manual_carrier_status(
  p_account uuid,p_actor uuid,p_order uuid,p_action text,p_reason text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_status text;
  v_from text;
  v_role public.operational_role_enum;
  v_to text;
  v_document uuid;
  v_reason text := nullif(btrim(p_reason),'');
BEGIN
  PERFORM public.order_logistics_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_action IS NULL OR p_action NOT IN ('process','finalize','reopen') THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_action');
  END IF;
  PERFORM public.order_logistics_lock(p_order);
  IF NOT EXISTS (
    SELECT 1 FROM public.order_tracking_modes tm
    WHERE tm.account_id=p_account AND tm.order_id=p_order AND tm.tracking_mode='manual'
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','manual_mode_required');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.order_shipments s
    WHERE s.account_id=p_account AND s.order_id=p_order
  ) THEN
    RETURN jsonb_build_object('ok',false,'reason','shalom_shipment_exists');
  END IF;

  SELECT p.status INTO v_status FROM public.order_manual_carrier_packaging p
    WHERE p.account_id=p_account AND p.order_id=p_order FOR UPDATE;
  v_from := COALESCE(v_status,'pending');

  -- A successful, recorded transport-receipt dispatch is the evidence for
  -- the manual progression; a claim/sending/uncertain dispatch is not enough.
  SELECT d.id INTO v_document
  FROM public.order_manual_carrier_receipt_dispatches r
  JOIN public.order_manual_carrier_documents d
    ON d.id=r.document_id AND d.account_id=r.account_id AND d.order_id=r.order_id
  WHERE r.account_id=p_account AND r.order_id=p_order AND r.status='sent'
    AND (r.resolution='confirmed_sent' OR EXISTS (
      SELECT 1 FROM public.messages m
      JOIN public.conversations c ON c.id=m.conversation_id
      WHERE c.account_id=r.account_id AND m.id=r.message_row_id AND m.status IN ('delivered','read')
    ))
    AND NOT EXISTS (
      SELECT 1 FROM public.order_manual_carrier_document_withdrawals w
      WHERE w.account_id=p_account AND w.document_id=r.document_id
    )
  ORDER BY r.finished_at DESC NULLS LAST, r.id DESC LIMIT 1;

  IF p_action='process' THEN
    IF v_status IN ('processed','finalized') THEN
      RETURN jsonb_build_object('ok',false,'reason','already_advanced');
    END IF;
    IF v_status IS NOT NULL AND v_status NOT IN ('packing','restarted') THEN
      RETURN jsonb_build_object('ok',false,'reason','invalid_status');
    END IF;
    IF v_document IS NULL THEN
      RETURN jsonb_build_object('ok',false,'reason','transport_receipt_send_required');
    END IF;
    IF v_status IS NULL THEN
      -- This table is also the existing manual status read model.
      -- No packaging step is performed or shown to the operator.
      INSERT INTO public.order_manual_carrier_packaging
        (account_id,order_id,receipt_document_id,status,started_by)
      VALUES (p_account,p_order,v_document,'processed',p_actor);
    ELSE
      UPDATE public.order_manual_carrier_packaging
        SET status='processed',receipt_document_id=v_document,updated_at=clock_timestamp()
        WHERE account_id=p_account AND order_id=p_order;
    END IF;
    v_to := 'processed';
    v_reason := null;
  ELSIF p_action='reopen' THEN
    SELECT operational_role INTO v_role FROM public.profiles
      WHERE account_id=p_account AND user_id=p_actor;
    IF v_role IS DISTINCT FROM 'supervisor' THEN
      RAISE EXCEPTION 'supervisor_required' USING ERRCODE='42501';
    END IF;
    IF v_status='processed' THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    IF v_status IS DISTINCT FROM 'finalized' THEN
      RETURN jsonb_build_object('ok',false,'reason','not_finalized');
    END IF;
    IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
      RETURN jsonb_build_object('ok',false,'reason','reason_required');
    END IF;
    v_to := 'processed';
    UPDATE public.order_manual_carrier_packaging
      SET status=v_to,updated_at=clock_timestamp()
      WHERE account_id=p_account AND order_id=p_order;
  ELSE
    IF v_status='finalized' THEN
      RETURN jsonb_build_object('ok',true,'changed',false,'status',v_status);
    END IF;
    IF v_status IS DISTINCT FROM 'processed' THEN
      RETURN jsonb_build_object('ok',false,'reason','not_processed');
    END IF;
    -- Historical manual orders sent via the older packaging method retain
    -- their previous ability to finalize. New ones use the transport receipt.
    IF v_document IS NULL AND NOT EXISTS (
      SELECT 1 FROM public.order_manual_packaging_dispatches d
      WHERE d.account_id=p_account AND d.order_id=p_order AND d.status='sent'
    ) THEN
      RETURN jsonb_build_object('ok',false,'reason','confirmed_receipt_required');
    END IF;
    v_to := 'finalized';
    v_reason := null;
    UPDATE public.order_manual_carrier_packaging
      SET status=v_to,updated_at=clock_timestamp()
      WHERE account_id=p_account AND order_id=p_order;
  END IF;

  INSERT INTO public.order_manual_carrier_status_events
    (account_id,order_id,from_status,to_status,actor_user_id,reason)
  VALUES (p_account,p_order,v_from,v_to,p_actor,v_reason);
  RETURN jsonb_build_object('ok',true,'changed',true,'status',v_to);
END;
$$;
ALTER FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)
 TO service_role;

COMMIT;
