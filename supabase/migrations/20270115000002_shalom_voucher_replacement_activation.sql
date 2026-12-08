-- SHALOM-VR-04. ADDITIVE except for a tightly scoped, guarded correction
-- path in order_logistics_guard and an explicit, audited Processado read rule.
-- Migration is OFF by default; never run on live DB without a separate GO.
ALTER TABLE public.order_voucher_replacement_candidates
 ADD COLUMN IF NOT EXISTS approved_by uuid,
 ADD COLUMN IF NOT EXISTS approved_at timestamptz;
ALTER TABLE public.order_voucher_replacement_candidates
 ADD CONSTRAINT order_voucher_replacement_approved_shape CHECK (
   (status = 'approved') = (approved_by IS NOT NULL AND approved_at IS NOT NULL)
 );

CREATE TABLE IF NOT EXISTS public.order_voucher_replacement_activations (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 account_id uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
 order_id uuid NOT NULL,
 candidate_id uuid NOT NULL UNIQUE REFERENCES public.order_voucher_replacement_candidates(id),
 previous_document_id uuid NOT NULL REFERENCES public.order_documents(id),
 new_document_id uuid NOT NULL UNIQUE REFERENCES public.order_documents(id),
 legacy_notice_id uuid REFERENCES public.order_customer_template_dispatches(id),
 old_identifier_version integer,
 new_identifier_version integer,
 activated_by uuid NOT NULL,
 activated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 CONSTRAINT order_vr_activation_same_account FOREIGN KEY (order_id,account_id)
  REFERENCES public.order_confirmations(id,account_id) ON DELETE CASCADE,
 CONSTRAINT order_vr_activation_versions CHECK (
  (old_identifier_version IS NULL AND new_identifier_version IS NULL)
  OR (old_identifier_version IS NOT NULL AND new_identifier_version IS NOT NULL
      AND new_identifier_version >= old_identifier_version)
 )
);
CREATE INDEX IF NOT EXISTS order_vr_activation_order_idx
 ON public.order_voucher_replacement_activations(account_id,order_id,activated_at DESC);
ALTER TABLE public.order_voucher_replacement_activations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.order_voucher_replacement_activations FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.order_voucher_replacement_activations TO authenticated,service_role;
DROP POLICY IF EXISTS order_vr_activation_select ON public.order_voucher_replacement_activations;
CREATE POLICY order_vr_activation_select ON public.order_voucher_replacement_activations
 FOR SELECT USING (public.order_logistics_access(account_id));

CREATE OR REPLACE FUNCTION public.order_voucher_replacement_activations_guard()
 RETURNS trigger LANGUAGE plpgsql SET search_path=public AS $$
BEGIN
 IF TG_OP='UPDATE' OR public.order_logistics_history_protected(OLD.account_id,OLD.order_id) THEN
   RAISE EXCEPTION 'voucher correction activation history is append-only' USING ERRCODE='42501';
 END IF;
 RETURN OLD;
END; $$;
ALTER FUNCTION public.order_voucher_replacement_activations_guard() OWNER TO postgres;
DROP TRIGGER IF EXISTS order_vr_activation_guard ON public.order_voucher_replacement_activations;
CREATE TRIGGER order_vr_activation_guard BEFORE UPDATE OR DELETE
 ON public.order_voucher_replacement_activations FOR EACH ROW
 EXECUTE FUNCTION public.order_voucher_replacement_activations_guard();

-- ONLY activation rows from the dedicated service_role-only RPC open this
-- narrow exemption. Both documents must have the expected immutable states.
CREATE OR REPLACE FUNCTION public.order_voucher_replacement_transition_allowed(
 p_account uuid,p_order uuid,p_old uuid,p_new uuid)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT EXISTS (
   SELECT 1 FROM public.order_voucher_replacement_activations a
   JOIN public.order_voucher_replacement_candidates c
     ON c.id=a.candidate_id AND c.account_id=a.account_id AND c.order_id=a.order_id
   JOIN public.order_documents old_doc
     ON old_doc.id=a.previous_document_id AND old_doc.account_id=a.account_id
        AND old_doc.order_id=a.order_id AND old_doc.kind='voucher'
        AND old_doc.status='superseded'
   JOIN public.order_documents new_doc
     ON new_doc.id=a.new_document_id AND new_doc.account_id=a.account_id
        AND new_doc.order_id=a.order_id AND new_doc.kind='voucher'
        AND new_doc.status='validated'
   WHERE a.account_id=p_account AND a.order_id=p_order
     AND a.previous_document_id=p_old AND a.new_document_id=p_new
     AND c.status='approved'
 ) $$;
ALTER FUNCTION public.order_voucher_replacement_transition_allowed(uuid,uuid,uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_voucher_replacement_transition_allowed(uuid,uuid,uuid,uuid)
 FROM PUBLIC,anon,authenticated,service_role;

-- Keep the prior sent voucher as a HISTORIC proof of Procesado. This does NOT
-- claim that V2 was sent and NEVER changes the customer message ledger.
-- When V2 is sent, its own sent record takes precedence naturally.
CREATE OR REPLACE FUNCTION public.order_voucher_notice_sent(
 p_account_id uuid,p_order_id uuid)
 RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=public AS $$
 SELECT public.order_logistics_access(p_account_id) AND EXISTS(
   SELECT 1 FROM public.order_logistics l
   JOIN public.order_documents current_doc
     ON current_doc.id=l.voucher_document_id AND current_doc.account_id=l.account_id
        AND current_doc.order_id=l.order_id
        AND current_doc.kind='voucher' AND current_doc.status='validated'
   WHERE l.account_id=p_account_id AND l.order_id=p_order_id
     AND (
       EXISTS (
         SELECT 1 FROM public.order_customer_template_dispatches d
         LEFT JOIN public.messages m ON m.id=d.message_row_id
         WHERE d.account_id=l.account_id AND d.order_id=l.order_id
           AND d.voucher_document_id=l.voucher_document_id
           AND d.kind='voucher' AND d.status='sent' AND m.status IS DISTINCT FROM 'failed'
       )
       OR EXISTS (
         SELECT 1 FROM public.order_voucher_replacement_activations a
         JOIN public.order_customer_template_dispatches d ON d.id=a.legacy_notice_id
         LEFT JOIN public.messages m ON m.id=d.message_row_id
         WHERE a.account_id=l.account_id AND a.order_id=l.order_id
           AND a.new_document_id=l.voucher_document_id
           AND d.account_id=l.account_id AND d.order_id=l.order_id
           AND d.kind='voucher' AND d.status='sent'
           AND m.status IS DISTINCT FROM 'failed'
       )
     )
 ) $$;
ALTER FUNCTION public.order_voucher_notice_sent(uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.order_voucher_notice_sent(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.order_voucher_notice_sent(uuid,uuid) TO authenticated,service_role;

-- Existing audit event vocabulary is extended, not rewritten.
ALTER TABLE public.order_voucher_replacement_events
 DROP CONSTRAINT IF EXISTS order_voucher_replacement_events_event_type_check;
ALTER TABLE public.order_voucher_replacement_events
 ADD CONSTRAINT order_voucher_replacement_events_event_type_check
 CHECK(event_type IN ('reviewed','revised','withdrawn','activated'));

-- Narrow copy of the existing SHALOM-PACK-SKIP-01 guard; ONLY the authenticated
-- activation transition receives an exception to frozen voucher rules.
CREATE OR REPLACE FUNCTION public.order_logistics_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_order_account UUID;
  v_doc RECORD;
  v_dispatch RECORD;
  v_cd RECORD;
  v_vr BOOLEAN := FALSE;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT o.account_id INTO v_order_account FROM public.order_confirmations o WHERE o.id = NEW.order_id;
    IF v_order_account IS DISTINCT FROM NEW.account_id THEN
      RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
    END IF;
    -- SPS: the mode is decided HERE, once, whatever the caller sent.
    IF NEW.ready_via_voucher_dispatch_id IS NOT NULL THEN
      RAISE EXCEPTION 'ready_via_voucher_dispatch_id cannot be set on insert' USING ERRCODE = '22023';
    END IF;
    NEW.packaging_mode := CASE WHEN EXISTS (
        SELECT 1
          FROM public.order_logistics_settings s
          JOIN public.order_confirmations o ON o.id = NEW.order_id AND o.account_id = NEW.account_id
         WHERE s.account_id = NEW.account_id AND s.shalom_voucher_direct_from IS NOT NULL AND o.created_at >= s.shalom_voucher_direct_from
      ) AND COALESCE((SELECT t.tracking_mode FROM public.order_tracking_modes t WHERE t.account_id = NEW.account_id AND t.order_id = NEW.order_id), 'shalom') = 'shalom'
      THEN 'voucher_direct' ELSE 'standard' END;
  ELSE
    -- Only a previously committed activation record from the dedicated RPC
    -- can permit a document-only correction. Normal ready/packing edits remain frozen.
    IF NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id THEN
      v_vr := public.order_voucher_replacement_transition_allowed(
        NEW.account_id, NEW.order_id, OLD.voucher_document_id, NEW.voucher_document_id);
    END IF;
    IF v_vr AND (
      (to_jsonb(NEW) - 'voucher_document_id' - 'validated_at' - 'validated_by' - 'version' - 'updated_at')
      IS DISTINCT FROM
      (to_jsonb(OLD) - 'voucher_document_id' - 'validated_at' - 'validated_by' - 'version' - 'updated_at')
      OR NEW.status IS DISTINCT FROM OLD.status
    ) THEN
      RAISE EXCEPTION 'only voucher correction fields may change' USING ERRCODE = '42501';
    END IF;
    IF NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.account_id IS DISTINCT FROM OLD.account_id OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'order_logistics identity is immutable' USING ERRCODE = '42501';
    END IF;
    IF OLD.status = 'ready_for_dispatch' AND NOT v_vr THEN
      RAISE EXCEPTION 'a ready_for_dispatch order is final for PR-04' USING ERRCODE = '42501';
    END IF;
    -- SPS: the mode never changes; the direct link is written only by the voucher_validated -> ready_for_dispatch transition.
    IF NEW.packaging_mode IS DISTINCT FROM OLD.packaging_mode THEN
      RAISE EXCEPTION 'packaging_mode is immutable' USING ERRCODE = '42501';
    END IF;
    IF NEW.ready_via_voucher_dispatch_id IS DISTINCT FROM OLD.ready_via_voucher_dispatch_id AND NOT (
      OLD.status = 'voucher_validated' AND NEW.status = 'ready_for_dispatch' AND NEW.packaging_mode = 'voucher_direct' AND NEW.ready_via_voucher_dispatch_id IS NOT NULL
    ) THEN
      RAISE EXCEPTION 'ready_via_voucher_dispatch_id is only set by the direct transition' USING ERRCODE = '22023';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
      (OLD.status = 'pending_voucher' AND NEW.status = 'voucher_validated')
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'packing')
      OR (OLD.status = 'packing' AND NEW.status = 'ready_for_dispatch')
      -- SPS: the only new transition
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'ready_for_dispatch' AND NEW.packaging_mode = 'voucher_direct' AND NEW.ready_via_voucher_dispatch_id IS NOT NULL)
    ) THEN
      RAISE EXCEPTION 'illegal logistics status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
    IF OLD.status IN ('packing') AND NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id AND NOT v_vr THEN
      RAISE EXCEPTION 'the voucher is frozen once packaging started' USING ERRCODE = '22023';
    END IF;
    IF NEW.version <= OLD.version THEN
      RAISE EXCEPTION 'version must increase' USING ERRCODE = '22023';
    END IF;
  END IF;

  IF NEW.voucher_document_id IS NOT NULL THEN
    SELECT d.account_id, d.order_id, d.kind, d.status INTO v_doc FROM public.order_documents d WHERE d.id = NEW.voucher_document_id;
    IF v_doc.account_id IS DISTINCT FROM NEW.account_id OR v_doc.order_id IS DISTINCT FROM NEW.order_id
       OR v_doc.kind IS DISTINCT FROM 'voucher' OR v_doc.status IS DISTINCT FROM 'validated' THEN
      RAISE EXCEPTION 'voucher does not belong to the order or is not validated' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.evidence_document_id IS NOT NULL THEN
    SELECT d.account_id, d.order_id, d.kind, d.status INTO v_doc FROM public.order_documents d WHERE d.id = NEW.evidence_document_id;
    IF v_doc.account_id IS DISTINCT FROM NEW.account_id OR v_doc.order_id IS DISTINCT FROM NEW.order_id
       OR v_doc.kind IS DISTINCT FROM 'evidence' OR v_doc.status IS DISTINCT FROM 'active' THEN
      RAISE EXCEPTION 'evidence does not belong to the order' USING ERRCODE = '42501';
    END IF;
  END IF;
  IF NEW.completed_dispatch_id IS NOT NULL THEN
    SELECT t.account_id, t.order_id, t.status INTO v_dispatch FROM public.order_template_dispatches t WHERE t.id = NEW.completed_dispatch_id;
    IF v_dispatch.account_id IS DISTINCT FROM NEW.account_id OR v_dispatch.order_id IS DISTINCT FROM NEW.order_id OR v_dispatch.status IS DISTINCT FROM 'sent' THEN
      RAISE EXCEPTION 'dispatch does not belong to the order or was not sent' USING ERRCODE = '42501';
    END IF;
  END IF;
  -- SPS: the direct link must be a SENT customer voucher dispatch of THIS order and THIS validated voucher.
  IF NEW.ready_via_voucher_dispatch_id IS NOT NULL THEN
    SELECT t.id, t.account_id, t.order_id, t.kind, t.status, t.voucher_document_id INTO v_cd
      FROM public.order_customer_template_dispatches t WHERE t.id = NEW.ready_via_voucher_dispatch_id;
    IF v_cd.account_id IS DISTINCT FROM NEW.account_id OR v_cd.order_id IS DISTINCT FROM NEW.order_id OR v_cd.kind IS DISTINCT FROM 'voucher'
       OR v_cd.status IS DISTINCT FROM 'sent' OR (
        v_cd.voucher_document_id IS DISTINCT FROM NEW.voucher_document_id AND NOT (
          v_vr AND EXISTS (
            SELECT 1 FROM public.order_voucher_replacement_activations a
            WHERE a.account_id=NEW.account_id AND a.order_id=NEW.order_id
              AND a.new_document_id=NEW.voucher_document_id
              AND a.previous_document_id=OLD.voucher_document_id
              AND a.legacy_notice_id=v_cd.id
          )
        )
      ) THEN
      RAISE EXCEPTION 'voucher dispatch does not belong to the order or was not sent' USING ERRCODE = '42501';
    END IF;
  END IF;

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_logistics_guard() OWNER TO postgres;

-- Atomic activation. If ANY operation fails, Postgres rolls everything back.
-- Always revalidates tenant, actor, state, staged file metadata, versions,
-- carrier, communication in-flight, destination and duplicate guide.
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
 -- Don't silently change a confirmed delivery destination. A separate
 -- supervisor-approved address-change operation will be required.
 IF btrim(c.reviewed_destination) IS DISTINCT FROM btrim(v_destination) THEN
   RETURN jsonb_build_object('ok',false,'reason','destination_change_requires_separate_approval');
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
   'notice_pending',true,'guide_changed',v_guide_changed);
END;
$$;
ALTER FUNCTION public.activate_shalom_voucher_replacement(
 uuid,uuid,uuid,uuid,integer,integer,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.activate_shalom_voucher_replacement(
 uuid,uuid,uuid,uuid,integer,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.activate_shalom_voucher_replacement(
 uuid,uuid,uuid,uuid,integer,integer,integer) TO service_role;
