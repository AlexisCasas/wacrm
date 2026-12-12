-- SHALOM-VR-05: independent supervisor confirmation of changed destination.
-- ADDITIVE and OFF by default; no existing production migration is edited.
-- Authorization alone never edits an order, sends Meta, or changes a guide.
ALTER TABLE public.order_logistics_settings
 ADD COLUMN IF NOT EXISTS shalom_voucher_destination_change_enabled boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS public.order_voucher_destination_authorizations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
 order_id uuid NOT NULL,
 candidate_id uuid NOT NULL REFERENCES public.order_voucher_replacement_candidates(id) ON DELETE CASCADE,
 candidate_version integer NOT NULL CHECK (candidate_version >= 1),
 logistics_version integer NOT NULL CHECK (logistics_version >= 1),
 shipment_version integer,
 previous_destination text NOT NULL CHECK (char_length(btrim(previous_destination)) BETWEEN 1 AND 150),
 new_destination text NOT NULL CHECK (char_length(btrim(new_destination)) BETWEEN 1 AND 150),
 reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 10 AND 300),
 customer_confirmation_attested boolean NOT NULL CHECK (customer_confirmation_attested),
 authorized_by uuid NOT NULL,
 authorized_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CONSTRAINT order_vr_destination_distinct CHECK (btrim(previous_destination) <> btrim(new_destination)),
 CONSTRAINT order_vr_destinations_order_fk FOREIGN KEY(order_id,account_id)
    REFERENCES public.order_confirmations(id,account_id) ON DELETE CASCADE,
 CONSTRAINT order_vr_destination_unique_candidate_review UNIQUE(candidate_id,candidate_version)
);
CREATE INDEX IF NOT EXISTS order_vr_destination_recent ON
 public.order_voucher_destination_authorizations(account_id,order_id,authorized_at DESC);
ALTER TABLE public.order_voucher_destination_authorizations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_voucher_destination_authorizations FROM PUBLIC,anon,authenticated;
GRANT SELECT ON public.order_voucher_destination_authorizations TO authenticated;
GRANT ALL ON public.order_voucher_destination_authorizations TO service_role;
DROP POLICY IF EXISTS order_vr_destination_select ON public.order_voucher_destination_authorizations;
CREATE POLICY order_vr_destination_select ON public.order_voucher_destination_authorizations
 FOR SELECT USING (public.order_logistics_access(account_id));

CREATE OR REPLACE FUNCTION public.order_vr_destination_audit_guard()
RETURNS trigger LANGUAGE plpgsql SET search_path=public AS $$
BEGIN
 RAISE EXCEPTION 'voucher destination approvals are append-only' USING ERRCODE='42501';
END $$;
ALTER FUNCTION public.order_vr_destination_audit_guard() OWNER TO postgres;
DROP TRIGGER IF EXISTS order_vr_destination_audit_guard ON public.order_voucher_destination_authorizations;
CREATE TRIGGER order_vr_destination_audit_guard
 BEFORE UPDATE OR DELETE ON public.order_voucher_destination_authorizations
 FOR EACH ROW EXECUTE FUNCTION public.order_vr_destination_audit_guard();

-- Strict authorization step, separate from activation. No writes to the order.
CREATE OR REPLACE FUNCTION public.authorize_shalom_voucher_destination(
 p_account uuid,p_actor uuid,p_order uuid,p_candidate uuid,
 p_expected_candidate_version integer,p_expected_logistics_version integer,
 p_expected_shipment_version integer,p_reason text,p_ack_customer boolean
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_actor text := public.order_logistics_actor(p_account,p_actor);
 v_role public.operational_role_enum;
 c public.order_voucher_replacement_candidates%ROWTYPE;
 l public.order_logistics%ROWTYPE;
 s public.order_shipments%ROWTYPE;
 o public.order_confirmations%ROWTYPE;
 v_existing public.order_voucher_destination_authorizations%ROWTYPE;
BEGIN
 PERFORM public.order_logistics_require_order(p_account,p_order);
 PERFORM public.order_payments_lock(p_order);
 PERFORM public.order_logistics_lock(p_order);
 PERFORM public.order_shipments_lock(p_order);

 SELECT operational_role INTO v_role FROM public.profiles
   WHERE user_id=p_actor AND account_id=p_account;
 IF v_role IS DISTINCT FROM 'supervisor' THEN
   RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
 END IF;
 IF NOT COALESCE((SELECT shalom_voucher_replacement_enabled AND
      shalom_voucher_destination_change_enabled FROM public.order_logistics_settings
      WHERE account_id=p_account),false) THEN
   RETURN jsonb_build_object('ok',false,'reason','feature_disabled');
 END IF;
 IF p_ack_customer IS DISTINCT FROM TRUE OR p_reason IS NULL
    OR char_length(btrim(p_reason)) NOT BETWEEN 10 AND 300 THEN
   RETURN jsonb_build_object('ok',false,'reason','reason_and_customer_ack_required');
 END IF;
 IF COALESCE((SELECT tracking_mode FROM public.order_tracking_modes
     WHERE account_id=p_account AND order_id=p_order),'shalom') <> 'shalom' THEN
    RETURN jsonb_build_object('ok',false,'reason','not_shalom');
 END IF;
 SELECT * INTO c FROM public.order_voucher_replacement_candidates
    WHERE account_id=p_account AND order_id=p_order AND id=p_candidate FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 IF c.status <> 'pending_review' OR c.reviewed_at IS NULL OR
    c.reason NOT IN ('wrong_destination','customer_change') THEN
   RETURN jsonb_build_object('ok',false,'reason','invalid_candidate');
 END IF;
 IF p_expected_candidate_version IS DISTINCT FROM c.row_version THEN
   RETURN jsonb_build_object('ok',false,'reason','stale_candidate');
 END IF;
 SELECT * INTO l FROM public.order_logistics WHERE order_id=p_order AND account_id=p_account FOR UPDATE;
 IF NOT FOUND OR l.voucher_document_id IS DISTINCT FROM c.replaces_document_id
    OR l.status NOT IN ('voucher_validated','packing','ready_for_dispatch') THEN
   RETURN jsonb_build_object('ok',false,'reason','stale_voucher');
 END IF;
 IF p_expected_logistics_version IS DISTINCT FROM l.version THEN
   RETURN jsonb_build_object('ok',false,'reason','stale_logistics');
 END IF;
 SELECT * INTO o FROM public.order_confirmations WHERE id=p_order AND account_id=p_account FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 IF c.reviewed_destination IS NULL OR
    char_length(btrim(c.reviewed_destination)) NOT BETWEEN 1 AND 150 OR
    btrim(c.reviewed_destination) IS NOT DISTINCT FROM btrim(o.destination) THEN
   RETURN jsonb_build_object('ok',false,'reason','destination_not_changed');
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_cancellations WHERE account_id=p_account AND order_id=p_order)
    OR EXISTS(SELECT 1 FROM public.order_finalizations WHERE account_id=p_account AND order_id=p_order AND cleared_at IS NULL)
    OR EXISTS(SELECT 1 FROM public.order_manual_deliveries WHERE account_id=p_account AND order_id=p_order) THEN
   RETURN jsonb_build_object('ok',false,'reason','order_closed');
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_template_dispatches WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
    OR EXISTS(SELECT 1 FROM public.order_customer_template_dispatches WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
    OR EXISTS(SELECT 1 FROM public.order_shipment_voucher_messages WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain')) THEN
   RETURN jsonb_build_object('ok',false,'reason','message_in_flight');
 END IF;
 SELECT * INTO s FROM public.order_shipments
   WHERE account_id=p_account AND order_id=p_order FOR UPDATE;
 IF FOUND THEN
   IF s.tracking_state NOT IN ('active','requires_attention') OR
      s.logistic_status IN ('in_transit','at_destination','delivered') OR
      s.suspended_at IS NOT NULL OR s.claim_token IS NOT NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','tracking_advanced');
   END IF;
   IF p_expected_shipment_version IS DISTINCT FROM s.identifier_version THEN
      RETURN jsonb_build_object('ok',false,'reason','stale_guide');
   END IF;
 ELSE
   IF p_expected_shipment_version IS NOT NULL THEN
      RETURN jsonb_build_object('ok',false,'reason','stale_guide');
   END IF;
 END IF;
 SELECT * INTO v_existing FROM public.order_voucher_destination_authorizations
  WHERE candidate_id=p_candidate AND candidate_version=c.row_version;
 IF FOUND THEN
   IF v_existing.account_id IS DISTINCT FROM p_account OR v_existing.order_id IS DISTINCT FROM p_order
      OR v_existing.previous_destination IS DISTINCT FROM btrim(o.destination)
      OR v_existing.new_destination IS DISTINCT FROM btrim(c.reviewed_destination)
      OR v_existing.logistics_version IS DISTINCT FROM l.version
      OR v_existing.shipment_version IS DISTINCT FROM s.identifier_version THEN
      RETURN jsonb_build_object('ok',false,'reason','authorization_conflict');
   END IF;
   RETURN jsonb_build_object('ok',true,'changed',false,'authorization_id',v_existing.id);
 END IF;
 INSERT INTO public.order_voucher_destination_authorizations
  (account_id,order_id,candidate_id,candidate_version,logistics_version,shipment_version,
   previous_destination,new_destination,reason,customer_confirmation_attested,authorized_by)
 VALUES(p_account,p_order,p_candidate,c.row_version,l.version,s.identifier_version,
        btrim(o.destination),btrim(c.reviewed_destination),btrim(p_reason),true,p_actor)
 RETURNING id INTO v_existing.id;
 RETURN jsonb_build_object('ok',true,'changed',true,'authorization_id',v_existing.id);
END $$;
ALTER FUNCTION public.authorize_shalom_voucher_destination(
 uuid,uuid,uuid,uuid,integer,integer,integer,text,boolean) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.authorize_shalom_voucher_destination(
 uuid,uuid,uuid,uuid,integer,integer,integer,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.authorize_shalom_voucher_destination(
 uuid,uuid,uuid,uuid,integer,integer,integer,text,boolean) TO service_role;

-- The existing voucher activation is redefined only to ACCEPT a matching
-- supervisor authorization. If the destination is unchanged, VR-04 semantics
-- are preserved byte-for-byte except a boolean in the response.

CREATE OR REPLACE FUNCTION public.activate_shalom_voucher_replacement(
 p_account uuid,p_actor uuid,p_order uuid,p_candidate uuid,
 p_expected_candidate_version integer,p_expected_logistics_version integer,
 p_expected_shipment_version integer DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_actor text := public.order_logistics_actor(p_account,p_actor);
 v_role public.operational_role_enum;
 c public.order_voucher_replacement_candidates%ROWTYPE;
 l public.order_logistics%ROWTYPE;
 s public.order_shipments%ROWTYPE;
 old_doc public.order_documents%ROWTYPE;
 v_destination text;
 v_notice uuid;
 v_destination_change boolean := false;
 v_destination_authorization public.order_voucher_destination_authorizations%ROWTYPE;
 v_edit jsonb;
 v_version integer;
 v_s_version integer;
 v_expected_new_ship_version integer;
 v_shipment_out jsonb;
 v_guide_changed boolean := false;
BEGIN
 PERFORM public.order_logistics_require_order(p_account,p_order);
 PERFORM public.order_payments_lock(p_order);
 PERFORM public.order_logistics_lock(p_order);
 PERFORM public.order_shipments_lock(p_order);

 IF NOT COALESCE((SELECT shalom_voucher_replacement_enabled FROM public.order_logistics_settings
                   WHERE account_id=p_account),false) THEN
   RETURN jsonb_build_object('ok',false,'reason','feature_disabled');
 END IF;
 IF NOT COALESCE((SELECT shalom_tracking_enabled FROM public.order_shipment_settings
                   WHERE account_id=p_account),false) THEN
   RETURN jsonb_build_object('ok',false,'reason','tracking_disabled');
 END IF;
 IF coalesce((SELECT tracking_mode FROM public.order_tracking_modes
              WHERE order_id=p_order AND account_id=p_account),'shalom') <> 'shalom' THEN
   RETURN jsonb_build_object('ok',false,'reason','not_shalom');
 END IF;
 SELECT * INTO c FROM public.order_voucher_replacement_candidates
  WHERE account_id=p_account AND order_id=p_order AND id=p_candidate FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_found'); END IF;
 SELECT * INTO l FROM public.order_logistics
  WHERE account_id=p_account AND order_id=p_order FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','missing_logistics'); END IF;

 -- Replay is harmless even with an old expected_version and never resends Meta.
 IF c.status='approved' AND l.voucher_document_id=c.id AND
    EXISTS (SELECT 1 FROM public.order_voucher_replacement_activations a
            WHERE a.account_id=p_account AND a.order_id=p_order
              AND a.candidate_id=c.id AND a.new_document_id=c.id) THEN
   RETURN jsonb_build_object('ok',true,'changed',false,'activated',true,
     'document_id',c.id,'logistics_version',l.version,'notice_pending',
     NOT EXISTS(SELECT 1 FROM public.order_customer_template_dispatches d
                 WHERE d.account_id=p_account AND d.order_id=p_order
                   AND d.kind='voucher' AND d.voucher_document_id=c.id AND d.status='sent'));
 END IF;
 IF c.status<>'pending_review' THEN
   RETURN jsonb_build_object('ok',false,'reason','candidate_closed');
 END IF;
 IF p_expected_candidate_version IS DISTINCT FROM c.row_version OR
    p_expected_logistics_version IS DISTINCT FROM l.version THEN
   RETURN jsonb_build_object('ok',false,'reason','stale');
 END IF;
 IF c.reviewed_at IS NULL OR c.reviewed_by IS NULL OR
    c.reviewed_guide_number !~ '^[0-9]{6,12}$' OR
    c.reviewed_guide_code !~ '^[A-Z0-9]{3,6}$' OR
    c.reviewed_destination IS NULL OR c.reviewed_destination='' THEN
   RETURN jsonb_build_object('ok',false,'reason','review_required');
 END IF;
 IF l.voucher_document_id IS DISTINCT FROM c.replaces_document_id OR
    l.status NOT IN ('voucher_validated','packing','ready_for_dispatch') THEN
   RETURN jsonb_build_object('ok',false,'reason','stale_voucher');
 END IF;
 SELECT operational_role INTO v_role FROM public.profiles
  WHERE account_id=p_account AND user_id=p_actor;
 IF l.status='ready_for_dispatch' AND v_role IS DISTINCT FROM 'supervisor' THEN
   RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
 END IF;
 SELECT * INTO old_doc FROM public.order_documents
  WHERE id=l.voucher_document_id AND account_id=p_account AND order_id=p_order
    AND kind='voucher' AND status='validated' FOR UPDATE;
 IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','stale_voucher'); END IF;
 IF old_doc.content_hash=c.content_hash THEN
   RETURN jsonb_build_object('ok',false,'reason','same_as_current');
 END IF;
 SELECT destination INTO v_destination FROM public.order_confirmations
  WHERE account_id=p_account AND id=p_order;
 -- New destination requires an exact, still-current SUPERVISOR authorization.
 -- Never accept a browser-provided approval flag or a stale authorization.
 IF btrim(c.reviewed_destination) IS DISTINCT FROM btrim(v_destination) THEN
   -- Preserve VR04's existing fail-closed rejection when the gate is OFF.
   IF NOT COALESCE((SELECT shalom_voucher_destination_change_enabled
                    FROM public.order_logistics_settings WHERE account_id=p_account),false) THEN
     RETURN jsonb_build_object('ok',false,'reason','destination_change_requires_separate_approval');
   END IF;
   IF v_role IS DISTINCT FROM 'supervisor' THEN
     RETURN jsonb_build_object('ok',false,'reason','supervisor_required');
   END IF;
   IF char_length(btrim(c.reviewed_destination)) NOT BETWEEN 1 AND 150 THEN
     RETURN jsonb_build_object('ok',false,'reason','invalid_destination');
   END IF;
   v_destination_change := true;
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_cancellations WHERE account_id=p_account AND order_id=p_order)
    OR EXISTS(SELECT 1 FROM public.order_finalizations WHERE account_id=p_account AND order_id=p_order AND cleared_at IS NULL)
    OR EXISTS(SELECT 1 FROM public.order_manual_deliveries WHERE account_id=p_account AND order_id=p_order) THEN
   RETURN jsonb_build_object('ok',false,'reason','order_closed');
 END IF;
 IF EXISTS(SELECT 1 FROM public.order_template_dispatches
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
    OR EXISTS(SELECT 1 FROM public.order_customer_template_dispatches
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain'))
    OR EXISTS(SELECT 1 FROM public.order_shipment_voucher_messages
    WHERE account_id=p_account AND order_id=p_order AND status IN ('claimed','sending','uncertain')) THEN
   RETURN jsonb_build_object('ok',false,'reason','message_in_flight');
 END IF;
 SELECT * INTO s FROM public.order_shipments
  WHERE account_id=p_account AND order_id=p_order FOR UPDATE;
 IF FOUND THEN
   IF s.tracking_state NOT IN ('active','requires_attention') OR
      s.logistic_status IN ('in_transit','at_destination','delivered') OR
      s.suspended_at IS NOT NULL OR s.claim_token IS NOT NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','tracking_advanced');
   END IF;
   IF p_expected_shipment_version IS DISTINCT FROM s.identifier_version THEN
     RETURN jsonb_build_object('ok',false,'reason','stale_guide');
   END IF;
   v_guide_changed := (s.tracking_number,s.tracking_code) IS DISTINCT FROM
       (c.reviewed_guide_number,c.reviewed_guide_code);
 ELSE
   IF p_expected_shipment_version IS NOT NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','stale_guide');
   END IF;
 END IF;
 -- A valid authorization is bound to the exact candidate review, prior and
 -- proposed destinations, logistics version and carrier identifier version.
 IF v_destination_change THEN
   SELECT a.* INTO v_destination_authorization
     FROM public.order_voucher_destination_authorizations a
    WHERE a.account_id=p_account AND a.order_id=p_order AND a.candidate_id=c.id
      AND a.candidate_version=c.row_version AND a.logistics_version=l.version
      AND a.shipment_version IS NOT DISTINCT FROM s.identifier_version
      AND a.previous_destination IS NOT DISTINCT FROM btrim(v_destination)
      AND a.new_destination=btrim(c.reviewed_destination)
    ORDER BY a.authorized_at DESC LIMIT 1;
   IF NOT FOUND THEN
     RETURN jsonb_build_object('ok',false,'reason','destination_change_requires_separate_approval');
   END IF;
 END IF;
 PERFORM public.order_shipments_guide_lock(p_account,c.reviewed_guide_number,c.reviewed_guide_code);
 IF public.order_shipments_guide_in_use(p_account,p_order,c.reviewed_guide_number,c.reviewed_guide_code) THEN
   RETURN jsonb_build_object('ok',false,'reason','guide_in_use');
 END IF;
 -- Existing sent proof (possibly the root of an earlier chain) stays tied
 -- to its ORIGINAL voucher. Never manufacture a 'sent' row for V2.
 IF l.ready_via_voucher_dispatch_id IS NOT NULL THEN
   -- The direct-processing proof is always its ORIGINAL sent notice.
   SELECT d.id INTO v_notice FROM public.order_customer_template_dispatches d
   LEFT JOIN public.messages m ON m.id=d.message_row_id
   WHERE d.id=l.ready_via_voucher_dispatch_id AND d.account_id=p_account AND d.order_id=p_order
     AND d.kind='voucher' AND d.status='sent' AND m.status IS DISTINCT FROM 'failed';
   IF v_notice IS NULL THEN
     RETURN jsonb_build_object('ok',false,'reason','historical_notice_missing');
   END IF;
 ELSE
   SELECT d.id INTO v_notice FROM public.order_customer_template_dispatches d
   LEFT JOIN public.messages m ON m.id=d.message_row_id
   WHERE d.account_id=p_account AND d.order_id=p_order
     AND d.voucher_document_id=old_doc.id AND d.kind='voucher' AND d.status='sent'
     AND m.status IS DISTINCT FROM 'failed' LIMIT 1;
   IF v_notice IS NULL THEN
     SELECT a.legacy_notice_id INTO v_notice FROM public.order_voucher_replacement_activations a
     WHERE a.account_id=p_account AND a.order_id=p_order AND a.new_document_id=old_doc.id
     ORDER BY a.activated_at DESC LIMIT 1;
   END IF;
 END IF;
 SELECT COALESCE(MAX(x.version),0)+1 INTO v_version FROM public.order_documents x
 WHERE x.account_id=p_account AND x.order_id=p_order AND x.kind='voucher';
 v_expected_new_ship_version := CASE WHEN s.id IS NULL THEN NULL
                                    WHEN v_guide_changed THEN s.identifier_version+1
                                    ELSE s.identifier_version END;

 -- Reuse the existing audited order-editor transaction; if any following
 -- document, guide or guard fails, THIS order edit and its audit roll back.
 -- The edit RPC is supervised, whitelists the destination field and never
 -- edits money, flow behavior or unrelated commercial information.
 IF v_destination_change THEN
   v_edit := public.edit_order_confirmation(
      p_account,p_actor,p_order,
      jsonb_build_object('destination',btrim(c.reviewed_destination)),
      'SHALOM-VR-05 voucher ' || c.id::text || ': ' || left(v_destination_authorization.reason,210));
   IF (v_edit->>'ok') IS DISTINCT FROM 'true' OR (v_edit->>'changed') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION 'destination edit refused during voucher activation' USING ERRCODE='55000';
   END IF;
 END IF;

 -- Only service_role can invoke this RPC; direct browser writes cannot create
 -- an activation, promote a candidate or open the logistics guard exemption.
 UPDATE public.order_voucher_replacement_candidates
   SET status='approved',approved_by=p_actor,approved_at=clock_timestamp(),row_version=row_version+1
 WHERE id=c.id;
 UPDATE public.order_documents SET status='superseded' WHERE id=old_doc.id;
 INSERT INTO public.order_documents (
    id,account_id,order_id,kind,status,association,version,request_key,storage_bucket,storage_path,
    original_filename,mime_type,size_bytes,content_hash,source,ocr_status,
    reviewed_data,reviewed_by,reviewed_at,validated_by,validated_at,uploaded_by
 ) VALUES(
    c.id,p_account,p_order,'voucher','validated','direct',v_version,'vr4-'||c.id::text,
    c.storage_bucket,c.storage_path,c.original_filename,c.mime_type,c.size_bytes,c.content_hash,
    'upload','none',jsonb_build_object('shalom_number',c.reviewed_guide_number,'shalom_code',c.reviewed_guide_code),
    c.reviewed_by,c.reviewed_at,p_actor,clock_timestamp(),c.created_by
 );

 -- FK to the new validated document now exists. This authorization record
 -- must be present before the tightly scoped logistics UPDATE trigger runs.
 INSERT INTO public.order_voucher_replacement_activations
   (account_id,order_id,candidate_id,previous_document_id,new_document_id,
    legacy_notice_id,old_identifier_version,new_identifier_version,activated_by)
 VALUES(p_account,p_order,c.id,old_doc.id,c.id,v_notice,
        s.identifier_version,v_expected_new_ship_version,p_actor)
;

 -- The carrier identifier is corrected before changing the current voucher,
 -- so H1 reconciliation sees an already-matching guide (including manual guides).
 IF s.id IS NOT NULL AND v_guide_changed THEN
   v_shipment_out := public.correct_order_shipment_identifier(
       p_account,p_actor,p_order,c.reviewed_guide_number,c.reviewed_guide_code,s.identifier_version,now());
   IF (v_shipment_out->>'ok') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION 'shipment correction refused: %',v_shipment_out->>'reason' USING ERRCODE='55000';
   END IF;
 END IF;
 UPDATE public.order_logistics SET voucher_document_id=c.id,validated_by=p_actor,
   validated_at=clock_timestamp(),version=version+1
 WHERE account_id=p_account AND order_id=p_order;

 -- For a processed order without a tracking row, ensure the corrected guide
 -- is registered; when H1 already created it, same-guide registration is a no-op.
 IF s.id IS NULL AND l.status='ready_for_dispatch' THEN
   v_shipment_out := public.register_order_shipment(
       p_account,p_actor,p_order,c.reviewed_guide_number,c.reviewed_guide_code,'manual',now());
   IF (v_shipment_out->>'ok') IS DISTINCT FROM 'true' THEN
     RAISE EXCEPTION 'shipment registration refused: %',v_shipment_out->>'reason' USING ERRCODE='55000';
   END IF;
 END IF;
 SELECT identifier_version INTO v_s_version FROM public.order_shipments
  WHERE account_id=p_account AND order_id=p_order;
 -- The activation record is append-only; we never revise prior evidence.
 INSERT INTO public.order_voucher_replacement_events
  (account_id,order_id,candidate_id,event_type,actor_user_id,detail)
 VALUES(p_account,p_order,c.id,'activated',p_actor,
   jsonb_build_object('previous_document_id',old_doc.id,'new_document_id',c.id,
     'guide_changed',v_guide_changed,'version',v_version,'historical_notice',v_notice IS NOT NULL));
 RETURN jsonb_build_object('ok',true,'changed',true,'activated',true,'document_id',c.id,
   'logistics_version',l.version+1,'identifier_version',v_s_version,
   'notice_pending',true,'guide_changed',v_guide_changed,
   'destination_changed',v_destination_change);
END;
$$;
ALTER FUNCTION public.activate_shalom_voucher_replacement(
 uuid,uuid,uuid,uuid,integer,integer,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.activate_shalom_voucher_replacement(
 uuid,uuid,uuid,uuid,integer,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.activate_shalom_voucher_replacement(
 uuid,uuid,uuid,uuid,integer,integer,integer) TO service_role;
