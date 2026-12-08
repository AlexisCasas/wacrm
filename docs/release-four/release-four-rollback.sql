-- RELEASE-FOUR-01 RECOVERY SQL (not a migration: never placed in supabase/migrations).
-- The five post-release migrations are additive. The only in-place changes to PRE-EXISTING objects are:
--   * function bodies replaced by #280 (order_logistics_guard, finish_order_customer_template, resolve_order_customer_template),
--     #281 (resolve_manual_carrier_receipt_send, flag_stale_manual_receipt_for_review, cancel_abandoned_manual_receipt_claim)
--     and #282 (order_ui_states, confirmed_orders_by_ui_status, inbox_conversation_order_states);
--   * two CHECK constraints widened: order_logistics_status_shape (#280) and conversation_routing_events_reason_check (#282).
-- This script restores the production (a3aab7a1) definition of each of them, extracted verbatim from the production migrations.
-- Every ADDITIVE object (tables, columns, new functions, guard triggers, wrappers) is KEPT: they hold audit history and are never called by the previous image.
-- It REFUSES (and changes nothing) while rows exist that the old CHECKs would reject:
--   * order_logistics rows with packaging_mode='voucher_direct', or
--   * conversation_routing_events rows with reason='order_admin_closed'.
-- Run (disposable DB proof in CI; production only with explicit GO):  PGOPTIONS='-c lock_timeout=3s -c statement_timeout=60s' psql -v ON_ERROR_STOP=1 -f release-four-rollback.sql
-- Preferred recovery is the IMAGE rollback (previous container kept parked): the previous image was proven against the NEW schema (CI job old-image-on-new-schema).
BEGIN;
DO $r$
BEGIN
  IF EXISTS (SELECT 1 FROM public.order_logistics WHERE packaging_mode = 'voucher_direct') THEN
    RAISE EXCEPTION 'RELEASE4_ROLLBACK_REFUSED: order_logistics rows in packaging_mode voucher_direct exist';
  END IF;
  IF EXISTS (SELECT 1 FROM public.conversation_routing_events WHERE reason = 'order_admin_closed') THEN
    RAISE EXCEPTION 'RELEASE4_ROLLBACK_REFUSED: conversation_routing_events with reason order_admin_closed exist';
  END IF;
END
$r$;

-- ===== #280 Shalom simplified packaging: restore production function definitions =====
-- order_logistics_guard  (production definition: 20261204000003_order_logistics_model.sql)
CREATE OR REPLACE FUNCTION public.order_logistics_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_order_account UUID;
  v_doc RECORD;
  v_dispatch RECORD;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT o.account_id INTO v_order_account FROM public.order_confirmations o WHERE o.id = NEW.order_id;
    IF v_order_account IS DISTINCT FROM NEW.account_id THEN
      RAISE EXCEPTION 'order does not belong to the account' USING ERRCODE = '42501';
    END IF;
  ELSE
    IF NEW.order_id IS DISTINCT FROM OLD.order_id OR NEW.account_id IS DISTINCT FROM OLD.account_id OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
      RAISE EXCEPTION 'order_logistics identity is immutable' USING ERRCODE = '42501';
    END IF;
    IF OLD.status = 'ready_for_dispatch' THEN
      RAISE EXCEPTION 'a ready_for_dispatch order is final for PR-04' USING ERRCODE = '42501';
    END IF;
    IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
      (OLD.status = 'pending_voucher' AND NEW.status = 'voucher_validated')
      OR (OLD.status = 'voucher_validated' AND NEW.status = 'packing')
      OR (OLD.status = 'packing' AND NEW.status = 'ready_for_dispatch')
    ) THEN
      RAISE EXCEPTION 'illegal logistics status transition % -> %', OLD.status, NEW.status USING ERRCODE = '22023';
    END IF;
    IF OLD.status IN ('packing') AND NEW.voucher_document_id IS DISTINCT FROM OLD.voucher_document_id THEN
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

  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
ALTER FUNCTION public.order_logistics_guard() OWNER TO postgres;

-- finish_order_customer_template  (production definition: 20261205000008_order_customer_templates.sql)
CREATE OR REPLACE FUNCTION public.finish_order_customer_template(
  p_account UUID,p_actor UUID,p_dispatch UUID,p_outcome TEXT,
  p_message_row UUID DEFAULT NULL,p_wamid TEXT DEFAULT NULL,p_error_code TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account,p_actor);
  v_row public.order_customer_template_dispatches%ROWTYPE;
BEGIN
  IF p_outcome NOT IN ('sent','failed','uncertain') THEN RAISE EXCEPTION 'invalid_outcome' USING ERRCODE='22023'; END IF;
  SELECT * INTO v_row FROM public.order_customer_template_dispatches
    WHERE id=p_dispatch AND account_id=p_account FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE='42501'; END IF;
  IF v_row.status NOT IN ('claimed','sending') THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_state','status',v_row.status);
  END IF;
  IF p_outcome IN ('sent','uncertain') AND v_row.status<>'sending' THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_state','status',v_row.status);
  END IF;
  UPDATE public.order_customer_template_dispatches SET
    status=p_outcome,finished_at=now(),message_row_id=COALESCE(p_message_row,message_row_id),
    wamid=COALESCE(p_wamid,wamid),error_code=p_error_code
    WHERE id=p_dispatch;
  RETURN jsonb_build_object('ok',true,'status',p_outcome);
END;
$$;
REVOKE ALL ON FUNCTION public.finish_order_customer_template(UUID,UUID,UUID,TEXT,UUID,TEXT,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.finish_order_customer_template(UUID,UUID,UUID,TEXT,UUID,TEXT,TEXT) TO service_role;

-- resolve_order_customer_template  (production definition: 20261205000008_order_customer_templates.sql)
CREATE OR REPLACE FUNCTION public.resolve_order_customer_template(
  p_account UUID,p_actor UUID,p_dispatch UUID,p_resolution TEXT
) RETURNS JSONB
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  v_name TEXT := public.order_logistics_actor(p_account,p_actor);
  v_status TEXT;
BEGIN
  IF p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') THEN
    RAISE EXCEPTION 'invalid_resolution' USING ERRCODE='22023';
  END IF;
  SELECT status INTO v_status FROM public.order_customer_template_dispatches
    WHERE id=p_dispatch AND account_id=p_account FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'forbidden' USING ERRCODE='42501'; END IF;
  IF v_status<>'uncertain' THEN RETURN jsonb_build_object('ok',false,'reason','not_uncertain'); END IF;
  UPDATE public.order_customer_template_dispatches SET
    status=CASE p_resolution WHEN 'confirmed_sent' THEN 'sent' ELSE 'failed' END,
    resolution=p_resolution,resolved_by=p_actor,resolved_at=now(),finished_at=now(),
    error_code=CASE p_resolution WHEN 'confirmed_sent' THEN NULL ELSE 'confirmed_not_sent' END
    WHERE id=p_dispatch;
  RETURN jsonb_build_object('ok',true,'status',CASE p_resolution WHEN 'confirmed_sent' THEN 'sent' ELSE 'failed' END);
END;
$$;
REVOKE ALL ON FUNCTION public.resolve_order_customer_template(UUID,UUID,UUID,TEXT) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_order_customer_template(UUID,UUID,UUID,TEXT) TO service_role;

-- ===== #281 Olva receipt resolution: restore production function definitions =====
-- resolve_manual_carrier_receipt_send  (production definition: 20261222000010_manual_receipt_uncertain_resolution.sql)
CREATE OR REPLACE FUNCTION public.resolve_manual_carrier_receipt_send(
 p_account uuid, p_actor uuid, p_order uuid, p_dispatch uuid,
 p_resolution text, p_reason text, p_wamid text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
 v_reason text := NULLIF(btrim(p_reason),'');
 v_wamid text := NULLIF(btrim(p_wamid),'');
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF p_resolution IS NULL OR p_resolution NOT IN ('confirmed_sent','confirmed_not_sent') THEN
  RETURN jsonb_build_object('ok',false,'reason','invalid_resolution');
 END IF;
 IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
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
 UPDATE public.order_manual_carrier_receipt_dispatches
 SET status=CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END,
     resolution=p_resolution, resolved_by=p_actor, resolved_at=clock_timestamp(),
     finished_at=clock_timestamp(),
     wamid=CASE WHEN p_resolution='confirmed_sent' THEN v_wamid ELSE NULL END,
     error_code=CASE WHEN p_resolution='confirmed_not_sent' THEN 'confirmed_not_sent' ELSE NULL END
 WHERE id=v_row.id;
 -- Separate audit record: do not overwrite human resolution reason or include PII.
 INSERT INTO public.order_manual_carrier_receipt_resolution_events
 (account_id,order_id,dispatch_id,actor_user_id,resolution,reason)
 VALUES (p_account,p_order,p_dispatch,p_actor,p_resolution,v_reason);
 RETURN jsonb_build_object('ok',true,'changed',true,
    'status',CASE WHEN p_resolution='confirmed_sent' THEN 'sent' ELSE 'failed' END);
END;
$$;
ALTER FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.resolve_manual_carrier_receipt_send(uuid,uuid,uuid,uuid,text,text,text)
 TO service_role;

-- flag_stale_manual_receipt_for_review  (production definition: 20261222000011_manual_receipt_stale_sending_review.sql)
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
  PERFORM public.order_logistics_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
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
  -- If the sender or provider is still active, review must NOT assert non-delivery.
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
REVOKE ALL ON FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.flag_stale_manual_receipt_for_review(uuid,uuid,uuid,uuid,text)
  TO service_role;

-- cancel_abandoned_manual_receipt_claim  (production definition: 20261222000012_manual_receipt_abandoned_claim.sql)
CREATE OR REPLACE FUNCTION public.cancel_abandoned_manual_receipt_claim(
 p_account uuid,p_actor uuid,p_order uuid,p_dispatch uuid,p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
 v_row public.order_manual_carrier_receipt_dispatches%ROWTYPE;
 v_reason text := NULLIF(btrim(p_reason),'');
BEGIN
 PERFORM public.order_logistics_actor(p_account,p_actor);
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF v_reason IS NULL OR char_length(v_reason)>500 OR v_reason ~ '[[:cntrl:]]' THEN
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
 -- A short grace period prevents cancelling a legitimate in-progress
 -- local transition. This does NOT imply delivery or non-delivery.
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
REVOKE ALL ON FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text)
 FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_abandoned_manual_receipt_claim(uuid,uuid,uuid,uuid,text)
 TO service_role;

-- ===== #282 Finalizar pedido read models: restore production function definitions =====
-- order_ui_states  (production definition: 20261207000002_processed_requires_voucher_notice.sql)
create or replace function public.order_ui_states(p_account_id uuid, p_order_ids uuid[])
returns table (order_id uuid, ui_status text)
language sql
stable
as $$
  select oc.id,
         public.order_ui_status(public.order_state_logistics(oc.account_id, oc.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code)
    from public.order_confirmations oc
    left join public.order_logistics l on l.order_id = oc.id
    left join public.order_shipments s on s.order_id = oc.id
   where oc.account_id = p_account_id
     and oc.id = any (p_order_ids)
     and public.order_logistics_access(p_account_id)
$$;
revoke all on function public.order_ui_states(uuid, uuid[]) from public, anon;
grant execute on function public.order_ui_states(uuid, uuid[]) to authenticated, service_role;

-- confirmed_orders_by_ui_status  (production definition: 20261207000002_processed_requires_voucher_notice.sql)
create or replace function public.confirmed_orders_by_ui_status(p_account_id uuid, p_status text, p_financial text default null)
returns setof public.order_confirmations
language sql
stable
as $$
  select oc.*
    from public.order_confirmations oc
    left join public.order_logistics l on l.order_id = oc.id
    left join public.order_shipments s on s.order_id = oc.id
    left join public.order_financials f on f.order_id = oc.id
   where oc.account_id = p_account_id
     and not exists (
       select 1 from public.confirmed_order_list_exclusions x where x.account_id = oc.account_id and x.order_id = oc.id
     )
     and public.order_logistics_access(p_account_id)
     and public.order_ui_status(public.order_state_logistics(oc.account_id, oc.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) = p_status
     and (
       p_financial is null
       or (p_financial = 'balance' and f.financial_status in ('unpaid', 'partially_paid'))
       or (p_financial <> 'balance' and f.financial_status = p_financial)
     )
$$;

-- inbox_conversation_order_states  (production definition: 20261207000002_processed_requires_voucher_notice.sql)
create or replace function public.inbox_conversation_order_states(p_account_id uuid, p_conversation_ids uuid[] default null)
returns table (conversation_id uuid, ui_status text, financial_status text)
language sql
stable
as $$
  select distinct on (x0.conversation_id) x0.conversation_id, st.ui_status, st.financial_status
    from (
      -- Orders with a contact: conversation = the (account_id, contact_id) one. LATERAL + OFFSET 0 keeps it an index lookup per ORDER: a plain
      -- join lets the planner hash the whole conversations table and run the row-level policy on every conversation of the account (about a second on a large account).
      select c.id as conversation_id, oc.id as order_id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        cross join lateral (
          select c0.id
            from public.conversations c0
           where c0.account_id = oc.account_id
             and c0.contact_id = oc.contact_id
           offset 0
        ) c
       where oc.account_id = p_account_id and oc.contact_id is not null
      union all
      -- Orders without a contact (exceptional): the conversation recorded on the order, when the caller can see it.
      select c.id, oc.id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        join public.conversations c on c.id = oc.conversation_id and c.account_id = oc.account_id
       where oc.account_id = p_account_id and oc.contact_id is null
    ) x0
    cross join lateral (
      select public.order_ui_status(public.order_state_logistics(o.account_id, o.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) as ui_status,
             f.financial_status
        from public.order_confirmations o
        left join public.order_logistics l on l.order_id = o.id
        left join public.order_shipments s on s.order_id = o.id
        left join public.order_financials f on f.order_id = o.id
       where o.id = x0.order_id
    ) st
   where public.order_logistics_access(p_account_id)
     and (p_conversation_ids is null or x0.conversation_id = any (p_conversation_ids))
   order by x0.conversation_id, (st.ui_status = 'finalized'), x0.confirmed_at desc, x0.order_id desc
$$;

-- ===== restore production CHECK order_logistics_status_shape (production definition: 20261204000003_order_logistics_model.sql) =====
ALTER TABLE public.order_logistics DROP CONSTRAINT IF EXISTS order_logistics_status_shape;
ALTER TABLE public.order_logistics
  ADD CONSTRAINT order_logistics_status_shape CHECK (
    (status = 'pending_voucher' AND voucher_document_id IS NULL AND evidence_document_id IS NULL AND packaging_started_at IS NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL)
    OR (status = 'voucher_validated' AND voucher_document_id IS NOT NULL AND validated_at IS NOT NULL AND evidence_document_id IS NULL AND packaging_started_at IS NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL)
    OR (status = 'packing' AND voucher_document_id IS NOT NULL AND packaging_started_at IS NOT NULL AND packaging_completed_at IS NULL AND completed_dispatch_id IS NULL)
    OR (status = 'ready_for_dispatch' AND voucher_document_id IS NOT NULL AND evidence_document_id IS NOT NULL AND packaging_started_at IS NOT NULL
        AND packaging_completed_at IS NOT NULL AND packaging_completed_by IS NOT NULL AND completed_dispatch_id IS NOT NULL)
  );

-- ===== restore production CHECK conversation_routing_events_reason_check (production definition: 20261204000017_order_finalization_routing_return.sql) =====
ALTER TABLE public.conversation_routing_events DROP CONSTRAINT IF EXISTS conversation_routing_events_reason_check;
ALTER TABLE public.conversation_routing_events ADD CONSTRAINT conversation_routing_events_reason_check
  CHECK (reason IN ('order_confirmed', 'derived_to_commercial', 'backfill', 'logistics_completed', 'order_finalized_grace_elapsed'));

COMMIT;
