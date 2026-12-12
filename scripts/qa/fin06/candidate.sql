-- FIN-06 candidate only. Install on disposable loopback after FIN-02/03/04.
BEGIN;
ALTER TABLE public.fin02_close_receipts ADD COLUMN generation integer NOT NULL DEFAULT 0 CHECK(generation>=0);
ALTER TABLE public.fin02_close_receipts DROP CONSTRAINT fin02_close_receipts_pkey;
ALTER TABLE public.fin02_close_receipts ADD PRIMARY KEY(order_id,generation);

-- Initial closure is retained forever. Events are the effective lifecycle thereafter.
CREATE TABLE public.fin06_order_events(
 account_id uuid NOT NULL,order_id uuid NOT NULL,generation integer NOT NULL CHECK(generation>=0),
 event_type text NOT NULL CHECK(event_type IN ('closed','reopened')),
 actor_id uuid NOT NULL,actor_name text NOT NULL,request_key uuid NOT NULL,
 reason text,created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
 conversation_id uuid,routing_version integer,routing_result text,
 previous_tracking_state text,shipment_id uuid,identifier_version integer,
 result jsonb NOT NULL DEFAULT '{}'::jsonb,
 PRIMARY KEY(order_id,generation,event_type),UNIQUE(account_id,request_key),
 FOREIGN KEY(order_id,account_id) REFERENCES public.order_confirmations(id,account_id),
 CHECK((event_type='closed' AND reason IS NULL) OR (event_type='reopened' AND generation>0 AND reason IS NOT NULL AND char_length(reason) BETWEEN 1 AND 500))
);
ALTER TABLE public.fin06_order_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.fin06_order_events FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.fin06_order_events TO authenticated,service_role;
CREATE POLICY fin06_events_read ON public.fin06_order_events FOR SELECT TO authenticated USING (public.order_logistics_access(account_id));
CREATE FUNCTION public.fin06_immutable() RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN RAISE EXCEPTION 'closure history is append-only' USING ERRCODE='42501'; END;
$$;
REVOKE ALL ON FUNCTION public.fin06_immutable() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER fin06_events_immutable BEFORE UPDATE OR DELETE ON public.fin06_order_events FOR EACH ROW EXECUTE FUNCTION public.fin06_immutable();
CREATE TRIGGER fin06_events_no_truncate BEFORE TRUNCATE ON public.fin06_order_events FOR EACH STATEMENT EXECUTE FUNCTION public.fin06_immutable();
CREATE TRIGGER fin06_receipts_immutable BEFORE UPDATE OR DELETE ON public.fin02_close_receipts FOR EACH ROW EXECUTE FUNCTION public.fin06_immutable();
CREATE TRIGGER fin06_receipts_no_truncate BEFORE TRUNCATE ON public.fin02_close_receipts FOR EACH STATEMENT EXECUTE FUNCTION public.fin06_immutable();
CREATE TRIGGER fin06_initial_no_truncate BEFORE TRUNCATE ON public.order_admin_closures FOR EACH STATEMENT EXECUTE FUNCTION public.fin06_immutable();

CREATE FUNCTION public.fin06_generation(p_account uuid,p_order uuid) RETURNS integer LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT coalesce(max(e.generation),0) FROM public.fin06_order_events e WHERE e.account_id=p_account AND e.order_id=p_order
$$;
REVOKE ALL ON FUNCTION public.fin06_generation(uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.fin06_generation(uuid,uuid) TO authenticated,service_role;
CREATE OR REPLACE FUNCTION public.fin04_is_closed(p_account uuid,p_order uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path='' AS $$
 SELECT coalesce((SELECT e.event_type='closed' FROM public.fin06_order_events e
   WHERE e.account_id=p_account AND e.order_id=p_order ORDER BY e.generation DESC,(e.event_type='closed') DESC LIMIT 1),
   EXISTS(SELECT 1 FROM public.order_admin_closures c WHERE c.account_id=p_account AND c.order_id=p_order))
$$;
CREATE OR REPLACE FUNCTION public.fin03_is_closed(p_account uuid,p_order uuid) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path='' AS $$
 SELECT public.fin04_is_closed(p_account,p_order) AND EXISTS(SELECT 1 FROM public.fin06_order_events e WHERE e.account_id=p_account AND e.order_id=p_order AND e.event_type='closed')
$$;
-- Legacy tracking mutation remains FIN-07; effective V2 predicate applies to every generation.
create or replace function public.order_ui_status_closed(p_account_id uuid, p_order_id uuid, p_ui_status text)
returns text
language sql
stable
as $$
  select case when public.fin04_is_closed(p_account_id,p_order_id)
              then 'finalized' else p_ui_status end
$$;
create or replace function public.close_order_administratively(p_account uuid, p_actor uuid, p_order uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
  v_role public.operational_role_enum;
  v_conv uuid;
  v_status text;
  v_stage text;
  v_result text;
begin
  v_name := public.order_logistics_actor(p_account, p_actor);
  select p.operational_role into v_role from public.profiles p where p.user_id = p_actor and p.account_id = p_account;
  if v_role is null or v_role not in ('logistics', 'supervisor') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.order_logistics_require_order(p_account, p_order);
  perform public.order_logistics_lock(p_order);

  if exists (select 1 from public.order_admin_closures c where c.order_id = p_order and c.account_id = p_account) then
    return jsonb_build_object('ok', true, 'changed', false);
  end if;
  if exists (select 1 from public.order_cancellations c where c.order_id = p_order and c.account_id = p_account) then
    return jsonb_build_object('ok', false, 'reason', 'order_cancelled');
  end if;
  if exists (select 1 from public.confirmed_order_list_exclusions x where x.order_id = p_order and x.account_id = p_account) then
    return jsonb_build_object('ok', false, 'reason', 'order_excluded');
  end if;
  if exists (select 1 from public.order_shipments s where s.order_id = p_order and s.account_id = p_account and (s.logistic_status = 'delivered' or s.tracking_state = 'delivered'))
     or exists (select 1 from public.order_manual_deliveries d where d.order_id = p_order and d.account_id = p_account) then
    return jsonb_build_object('ok', false, 'reason', 'already_delivered');
  end if;
  select l.status into v_status from public.order_logistics l
   where l.order_id = p_order and l.account_id = p_account
     and exists (select 1 from public.order_documents doc where doc.id = l.voucher_document_id and doc.account_id = l.account_id
                  and doc.order_id = l.order_id and doc.kind = 'voucher' and doc.status = 'validated');
  if v_status is null or v_status not in ('voucher_validated', 'packing', 'ready_for_dispatch') then
    return jsonb_build_object('ok', false, 'reason', 'voucher_not_validated');
  end if;

  select o.conversation_id into v_conv from public.order_confirmations o where o.id = p_order and o.account_id = p_account;
  if v_conv is null then
    v_result := 'no_conversation';
  else
    -- the SAME routing-row lock every other routing path takes
    select r.stage into v_stage from public.conversation_routing r where r.conversation_id = v_conv and r.account_id = p_account for update;
    if not found or v_stage = 'commercial' then
      v_result := 'not_in_logistics';
    elsif exists (
      select 1 from public.order_confirmations o2
       where o2.conversation_id = v_conv and o2.account_id = p_account and o2.id <> p_order
         and not public.fin04_is_closed(p_account,o2.id)
         and not exists (select 1 from public.order_cancellations oc where oc.order_id = o2.id)
         and not exists (select 1 from public.confirmed_order_list_exclusions x2 where x2.order_id = o2.id and x2.account_id = o2.account_id)
         and not exists (select 1 from public.order_shipments s2 where s2.order_id = o2.id and (s2.logistic_status = 'delivered' or s2.tracking_state = 'delivered'))
         and not exists (select 1 from public.order_manual_deliveries d2 where d2.order_id = o2.id)
    ) then
      v_result := 'kept_other_orders';
    else
      update public.conversation_routing r
         set stage = 'commercial', updated_at = clock_timestamp(), updated_by = p_actor, version = r.version + 1
       where r.conversation_id = v_conv and r.account_id = p_account;
      insert into public.conversation_routing_events (account_id, conversation_id, from_stage, to_stage, reason, actor_user_id, actor_name, order_id)
      values (p_account, v_conv, v_stage, 'commercial', 'order_admin_closed', p_actor, v_name, p_order);
      v_result := 'returned';
    end if;
  end if;

  insert into public.order_admin_closures (order_id, account_id, closed_by, closed_by_name, conversation_id, routing_result)
  values (p_order, p_account, p_actor, v_name, v_conv, v_result);
  return jsonb_build_object('ok', true, 'changed', true, 'routing', v_result);
end;
$$;
create or replace function public.fin06_close_internal(p_account uuid, p_actor uuid, p_order uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
  v_role public.operational_role_enum;
  v_conv uuid;
  v_status text;
  v_stage text;
  v_result text;
begin
  v_name := public.order_logistics_actor(p_account, p_actor);
  select p.operational_role into v_role from public.profiles p where p.user_id = p_actor and p.account_id = p_account;
  if v_role is null or v_role not in ('logistics', 'supervisor') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.order_logistics_require_order(p_account, p_order);
  perform public.order_logistics_lock(p_order);

  if public.fin04_is_closed(p_account,p_order) then
    return jsonb_build_object('ok', true, 'changed', false);
  end if;
  if exists (select 1 from public.order_cancellations c where c.order_id = p_order and c.account_id = p_account) then
    return jsonb_build_object('ok', false, 'reason', 'order_cancelled');
  end if;
  if exists (select 1 from public.confirmed_order_list_exclusions x where x.order_id = p_order and x.account_id = p_account) then
    return jsonb_build_object('ok', false, 'reason', 'order_excluded');
  end if;
  if exists (select 1 from public.order_shipments s where s.order_id = p_order and s.account_id = p_account and (s.logistic_status = 'delivered' or s.tracking_state = 'delivered'))
     or exists (select 1 from public.order_manual_deliveries d where d.order_id = p_order and d.account_id = p_account) then
    return jsonb_build_object('ok', false, 'reason', 'already_delivered');
  end if;
  select l.status into v_status from public.order_logistics l
   where l.order_id = p_order and l.account_id = p_account
     and exists (select 1 from public.order_documents doc where doc.id = l.voucher_document_id and doc.account_id = l.account_id
                  and doc.order_id = l.order_id and doc.kind = 'voucher' and doc.status = 'validated');
  if v_status is null or v_status not in ('voucher_validated', 'packing', 'ready_for_dispatch') then
    return jsonb_build_object('ok', false, 'reason', 'voucher_not_validated');
  end if;

  select o.conversation_id into v_conv from public.order_confirmations o where o.id = p_order and o.account_id = p_account;
  if v_conv is null then
    v_result := 'no_conversation';
  else
    -- the SAME routing-row lock every other routing path takes
    select r.stage into v_stage from public.conversation_routing r where r.conversation_id = v_conv and r.account_id = p_account for update;
    if not found or v_stage = 'commercial' then
      v_result := 'not_in_logistics';
    elsif exists (
      select 1 from public.order_confirmations o2
       where o2.conversation_id = v_conv and o2.account_id = p_account and o2.id <> p_order
         and not public.fin04_is_closed(p_account,o2.id)
         and not exists (select 1 from public.order_cancellations oc where oc.order_id = o2.id)
         and not exists (select 1 from public.confirmed_order_list_exclusions x2 where x2.order_id = o2.id and x2.account_id = o2.account_id)
         and not exists (select 1 from public.order_shipments s2 where s2.order_id = o2.id and (s2.logistic_status = 'delivered' or s2.tracking_state = 'delivered'))
         and not exists (select 1 from public.order_manual_deliveries d2 where d2.order_id = o2.id)
    ) then
      v_result := 'kept_other_orders';
    else
      update public.conversation_routing r
         set stage = 'commercial', updated_at = clock_timestamp(), updated_by = p_actor, version = r.version + 1
       where r.conversation_id = v_conv and r.account_id = p_account;
      insert into public.conversation_routing_events (account_id, conversation_id, from_stage, to_stage, reason, actor_user_id, actor_name, order_id)
      values (p_account, v_conv, v_stage, 'commercial', 'order_admin_closed', p_actor, v_name, p_order);
      v_result := 'returned';
    end if;
  end if;

  insert into public.order_admin_closures (order_id, account_id, closed_by, closed_by_name, conversation_id, routing_result)
  values (p_order, p_account, p_actor, v_name, v_conv, v_result) on conflict(order_id) do nothing;
  return jsonb_build_object('ok', true, 'changed', true, 'routing', v_result);
end;
$$;
REVOKE ALL ON FUNCTION public.fin06_close_internal(uuid,uuid,uuid) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.fin02_close_snapshot(p_account uuid,p_actor uuid,p_order uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  f public.order_financials%ROWTYPE;
  v_total numeric(12,2);
  v_paid numeric;
  v_status text;
  v_reason text;
BEGIN
  PERFORM public.order_payments_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF public.fin04_is_closed(p_account,p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','already_closed','generation',public.fin06_generation(p_account,p_order));
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_cancellations c WHERE c.account_id=p_account AND c.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','order_cancelled');
  END IF;
  IF EXISTS (SELECT 1 FROM public.confirmed_order_list_exclusions c WHERE c.account_id=p_account AND c.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','order_excluded');
  END IF;
  -- Retain the existing delivered restriction pending explicit functional ratification.
  IF EXISTS (SELECT 1 FROM public.order_shipments s WHERE s.account_id=p_account AND s.order_id=p_order AND (s.logistic_status='delivered' OR s.tracking_state='delivered'))
    OR EXISTS (SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id=p_account AND d.order_id=p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','already_delivered');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_logistics l JOIN public.order_documents d
      ON d.id=l.voucher_document_id AND d.account_id=l.account_id AND d.order_id=l.order_id
    WHERE l.account_id=p_account AND l.order_id=p_order AND l.status IN ('voucher_validated','packing','ready_for_dispatch')
      AND d.kind='voucher' AND d.status='validated'
  ) THEN RETURN jsonb_build_object('ok',false,'reason','voucher_not_validated'); END IF;
  SELECT o.price INTO v_total FROM public.order_confirmations o WHERE o.account_id=p_account AND o.id=p_order;
  SELECT * INTO f FROM public.order_financials x WHERE x.account_id=p_account AND x.order_id=p_order;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok',false,'reason','not_tracked'); END IF;
  IF v_total IS NULL OR v_total <= 0 OR v_total = 'NaN'::numeric THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_total');
  END IF;
  SELECT coalesce(sum(m.amount),0) INTO v_paid FROM public.order_payments m
    WHERE m.account_id=p_account AND m.order_id=p_order AND m.status='confirmed';
  v_status := CASE WHEN v_paid=0 THEN 'unpaid' WHEN v_paid>=v_total THEN 'paid' ELSE 'partially_paid' END;
  IF f.paid_confirmed IS DISTINCT FROM v_paid OR f.financial_status IS DISTINCT FROM v_status THEN
    v_reason := 'financial_inconsistent';
  ELSIF EXISTS (SELECT 1 FROM public.order_payments m WHERE m.account_id=p_account AND m.order_id=p_order AND m.status='recorded') THEN
    v_reason := 'payment_under_review';
  END IF;
  IF v_reason IS NOT NULL THEN RETURN jsonb_build_object('ok',false,'reason',v_reason); END IF;
  RETURN jsonb_build_object('ok',true,'total',v_total::text,'paid',v_paid::numeric(12,2)::text,
    'balance',greatest(v_total-v_paid,0)::numeric(12,2)::text,'currency','PEN','version',f.version,'generation',public.fin06_generation(p_account,p_order));
END;
$$;
DROP FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz);
CREATE OR REPLACE FUNCTION public.fin02_close_with_payment(
  p_account uuid,p_actor uuid,p_order uuid,p_request uuid,
  p_expected_total text,p_expected_paid text,p_expected_version integer,
  p_confirm_collected boolean,p_declared_paid_at timestamptz DEFAULT NULL,p_expected_generation integer DEFAULT 0
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_snapshot jsonb;
  v_fingerprint jsonb;
  v_receipt public.fin02_close_receipts%ROWTYPE;
  v_amount numeric(12,2);
  v_paid numeric(12,2);
  v_payment uuid;
  v_register jsonb;
  v_confirm jsonb;
  v_close jsonb;
  v_result jsonb;
  v_now timestamptz;
BEGIN
  PERFORM public.order_payments_actor(p_account,p_actor);
  PERFORM public.order_logistics_require_order(p_account,p_order);
  IF p_request IS NULL OR p_expected_total IS NULL OR p_expected_paid IS NULL OR p_expected_version IS NULL THEN
    RETURN jsonb_build_object('ok',false,'reason','invalid_request');
  END IF;
  v_fingerprint := jsonb_build_object('actor',p_actor,'order',p_order,'total',p_expected_total,'paid',p_expected_paid,
    'version',p_expected_version,'confirmed',p_confirm_collected,'declared_paid_at',p_declared_paid_at);
  PERFORM public.order_logistics_lock(p_order);
  PERFORM public.order_payments_lock(p_order);
  PERFORM public.order_shipments_lock(p_order);
  IF p_expected_generation IS DISTINCT FROM public.fin06_generation(p_account,p_order) THEN
    RETURN jsonb_build_object('ok',false,'reason','stale');
  END IF;
  SELECT * INTO v_receipt FROM public.fin02_close_receipts r WHERE r.account_id=p_account AND r.request_key=p_request;
  IF FOUND THEN
    IF v_receipt.generation IS DISTINCT FROM p_expected_generation OR v_receipt.fingerprint IS DISTINCT FROM v_fingerprint THEN RETURN jsonb_build_object('ok',false,'reason','request_key_conflict'); END IF;
    RETURN v_receipt.result || jsonb_build_object('replayed',true,'changed',false);
  END IF;
  v_snapshot := public.fin02_close_snapshot(p_account,p_actor,p_order);
  IF (v_snapshot->>'ok') IS DISTINCT FROM 'true' THEN RETURN v_snapshot; END IF;
  IF v_snapshot->>'total' IS DISTINCT FROM p_expected_total OR v_snapshot->>'paid' IS DISTINCT FROM p_expected_paid
     OR (v_snapshot->>'version')::integer IS DISTINCT FROM p_expected_version THEN
    RETURN jsonb_build_object('ok',false,'reason','stale','snapshot',v_snapshot);
  END IF;
  v_amount := (v_snapshot->>'balance')::numeric;
  v_paid := (v_snapshot->>'paid')::numeric;
  v_now := clock_timestamp();
  IF v_amount > 0 THEN
    IF p_confirm_collected IS NOT TRUE THEN RETURN jsonb_build_object('ok',false,'reason','collection_confirmation_required'); END IF;
    -- Existing ledger paid_at is NOT NULL. Require a declared date; do not invent it.
    IF p_declared_paid_at IS NULL OR NOT isfinite(p_declared_paid_at) OR p_declared_paid_at > v_now THEN
      RETURN jsonb_build_object('ok',false,'reason','declared_payment_date_required');
    END IF;
    v_register := public.register_order_payment(p_account,p_actor,p_order,'fin02:'||p_request::text,
      v_amount::text,CASE WHEN v_paid=0 THEN 'full' ELSE 'balance' END,NULL,NULL,p_declared_paid_at,NULL,
      'Cobro total declarado por el operador al finalizar; sin verificación bancaria implícita.','formal_close',v_now);
    IF v_register->>'ok' IS DISTINCT FROM 'true' OR v_register->>'created' IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION 'fin02_register_failed' USING ERRCODE='P0001';
    END IF;
    v_payment := (v_register->>'payment_id')::uuid;
    v_confirm := public.confirm_order_payment(p_account,p_actor,v_payment,(v_register->>'row_version')::integer,NULL,v_now);
    IF v_confirm->>'ok' IS DISTINCT FROM 'true' OR v_confirm->>'financial_status' IS DISTINCT FROM 'paid'
       OR (v_confirm->>'pending_balance')::numeric IS DISTINCT FROM 0::numeric THEN
      RAISE EXCEPTION 'fin02_confirm_failed' USING ERRCODE='P0001';
    END IF;
  END IF;
  -- The existing close function revalidates eligibility and routing. Business refusals
  -- AFTER financial writes must raise, not return an ok:false that commits the payment.
  v_close := public.fin06_close_internal(p_account,p_actor,p_order);
  IF v_close->>'ok' IS DISTINCT FROM 'true' OR v_close->>'changed' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'fin02_close_failed' USING ERRCODE='P0001';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.order_financials f JOIN public.order_confirmations o ON o.id=f.order_id AND o.account_id=f.account_id
      WHERE f.order_id=p_order AND f.account_id=p_account AND f.financial_status='paid' AND f.paid_confirmed>=o.price
  ) THEN RAISE EXCEPTION 'fin02_postcondition_failed' USING ERRCODE='P0001'; END IF;
  v_result := jsonb_build_object('ok',true,'changed',true,'replayed',false,'payment_id',v_payment,
    'amount_registered',v_amount::text,'balance','0.00','routing',v_close->>'routing');
  INSERT INTO public.fin02_close_receipts(order_id,account_id,request_key,fingerprint,result,generation)
    VALUES(p_order,p_account,p_request,v_fingerprint,v_result,p_expected_generation);
  RETURN v_result;
END;
$$;
ALTER FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz,integer) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz,integer) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.fin02_close_with_payment(uuid,uuid,uuid,uuid,text,text,integer,boolean,timestamptz,integer) TO service_role;

-- Record authoritative pre-stop tracking and post-close routing before FIN-03/04 AFTER triggers.
CREATE FUNCTION public.fin06_record_close() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE s public.order_shipments%ROWTYPE; v_conv uuid; v_version integer; v_actor uuid; v_name text;
BEGIN
 v_actor:=(NEW.fingerprint->>'actor')::uuid;
 v_name:=public.order_logistics_actor(NEW.account_id,v_actor);
 SELECT o.conversation_id INTO v_conv FROM public.order_confirmations o WHERE o.id=NEW.order_id AND o.account_id=NEW.account_id;
 SELECT r.version INTO v_version FROM public.conversation_routing r WHERE r.account_id=NEW.account_id AND r.conversation_id=v_conv;
 SELECT * INTO s FROM public.order_shipments x WHERE x.account_id=NEW.account_id AND x.order_id=NEW.order_id FOR UPDATE;
 INSERT INTO public.fin06_order_events(account_id,order_id,generation,event_type,actor_id,actor_name,request_key,conversation_id,routing_version,routing_result,previous_tracking_state,shipment_id,identifier_version)
 VALUES(NEW.account_id,NEW.order_id,NEW.generation,'closed',v_actor,v_name,NEW.request_key,v_conv,v_version,NEW.result->>'routing',s.tracking_state,s.id,s.identifier_version);
 RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.fin06_record_close() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER fin06_record_close BEFORE INSERT ON public.fin02_close_receipts FOR EACH ROW EXECUTE FUNCTION public.fin06_record_close();
CREATE OR REPLACE FUNCTION public.fin03_on_close() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE s public.order_shipments%ROWTYPE; c public.order_admin_closures%ROWTYPE; m record; v_now timestamptz:=clock_timestamp();
BEGIN
 SELECT * INTO STRICT c FROM public.order_admin_closures x WHERE x.order_id=NEW.order_id AND x.account_id=NEW.account_id;
 c.closed_by := (NEW.fingerprint->>'actor')::uuid;
 c.closed_by_name := public.order_logistics_actor(NEW.account_id,c.closed_by);
 SELECT * INTO s FROM public.order_shipments x WHERE x.order_id=NEW.order_id AND x.account_id=NEW.account_id FOR UPDATE;
 IF FOUND AND s.tracking_state IN ('active','requires_attention') THEN
   UPDATE public.order_shipments SET tracking_state='stopped',stop_reason='formal_close',
     stopped_by=c.closed_by,stopped_at=v_now,next_poll_at=NULL,claim_token=NULL,lease_until=NULL
     WHERE id=s.id;
   PERFORM public.order_shipments_resolve_alerts(NEW.account_id,NEW.order_id,'stopped',c.closed_by,c.closed_by_name,s.identifier_version,v_now);
   PERFORM public.order_shipments_log(NEW.account_id,NEW.order_id,'tracking_stopped',s.logistic_status,NULL,s.identifier_version,c.closed_by,c.closed_by_name,
     jsonb_build_object('reason','formal_close','previous_state',s.tracking_state,'previous_suspended_reason',s.suspended_reason));
 END IF;
 -- Keep in-flight sending rows for honest completion/uncertain resolution.
 FOR m IN UPDATE public.order_shipment_messages SET status='skipped',error_code='formal_order_closed',
     finished_at=v_now,claim_token=NULL,lease_until=NULL,next_attempt_at=NULL
     WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND status IN ('pending','claimed','failed')
     RETURNING id,destination_episode
 LOOP
   PERFORM public.order_shipments_log(NEW.account_id,NEW.order_id,'destination_customer_message_skipped',NULL,NULL,s.identifier_version,c.closed_by,c.closed_by_name,
     jsonb_build_object('reason','formal_order_closed','message_id',m.id,'episode',m.destination_episode));
 END LOOP;
 UPDATE public.order_shipment_voucher_messages SET status='skipped',error_code='formal_order_closed',
   finished_at=v_now,claim_token=NULL,lease_until=NULL
   WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND status IN ('claimed','failed');
 FOR m IN UPDATE public.shalom_pickup_notices SET status='excluded',reason='formal_order_closed',blockers=ARRAY['formal_order_closed'],
     retryable=false,claim_token=NULL,lease_until=NULL,next_attempt_at=NULL,updated_at=v_now
     WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND status IN ('blocked','pending','claimed','failed')
     RETURNING id
 LOOP
   PERFORM public.shalom_pickup_notice_log(m.id,'excluded',c.closed_by,jsonb_build_object('reason','formal_order_closed'));
 END LOOP;
 RETURN NEW;
END;
$$;
CREATE OR REPLACE FUNCTION public.fin04_on_close() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE i public.logistics_incidents%ROWTYPE; c public.order_admin_closures%ROWTYPE;
 v_system CONSTANT uuid:='00000000-0000-0000-0000-000000000000'; v_now timestamptz:=clock_timestamp();
BEGIN
 IF NOT pg_try_advisory_xact_lock(hashtextextended('fin04_audit:'||NEW.order_id::text,0)) THEN
   RAISE EXCEPTION 'formal_close_concurrent_retry' USING ERRCODE='40001';
 END IF;
 SELECT * INTO STRICT c FROM public.order_admin_closures x WHERE x.order_id=NEW.order_id AND x.account_id=NEW.account_id;
 c.closed_by := (NEW.fingerprint->>'actor')::uuid;
 c.closed_by_name := public.order_logistics_actor(NEW.account_id,c.closed_by);
 FOR i IN SELECT x.* FROM public.logistics_incidents x
   WHERE x.account_id=NEW.account_id AND x.status<>'resolved'
     AND (x.order_id=NEW.order_id OR (x.subject_kind='document' AND EXISTS (
       SELECT 1 FROM public.order_documents d WHERE d.account_id=NEW.account_id AND d.id=x.subject_id AND d.order_id=NEW.order_id)))
     AND x.type_code IN ('AUD-01','AUD-02','AUD-03','AUD-04','AUD-05','AUD-06','AUD-07','AUD-08','AUD-09','AUD-10','AUD-13','AUD-14')
     AND NOT (x.type_code='AUD-10' AND EXISTS(SELECT 1 FROM public.non_pickup_cases z WHERE z.account_id=NEW.account_id AND z.order_id=NEW.order_id AND z.management_status<>'resolved'))
   ORDER BY x.id FOR UPDATE
 LOOP
   IF i.status='detected' THEN
     UPDATE public.logistics_incidents SET status='in_progress',assignee_user_id=v_system,assignee_name='system',
       started_at=v_now,updated_at=v_now,row_version=row_version+1 WHERE id=i.id RETURNING * INTO i;
     INSERT INTO public.logistics_incident_events(account_id,incident_id,version,event_type,from_status,to_status,actor_user_id,actor_name,actor_role,reason,detail)
       VALUES(NEW.account_id,i.id,i.row_version,'assigned','detected','in_progress',v_system,'system','system','pedido_finalizado',
       jsonb_build_object('source','formal_close','closed_by',c.closed_by,'request_key',NEW.request_key));
   END IF;
   UPDATE public.logistics_incidents SET status='resolved',resolution='pedido_finalizado',resolved_at=v_now,
     resolved_by=v_system,resolved_by_name='system',updated_at=v_now,row_version=row_version+1 WHERE id=i.id RETURNING * INTO i;
   INSERT INTO public.logistics_incident_events(account_id,incident_id,version,event_type,from_status,to_status,actor_user_id,actor_name,actor_role,reason,detail)
     VALUES(NEW.account_id,i.id,i.row_version,'resolved','in_progress','resolved',v_system,'system','system','pedido_finalizado',
       jsonb_build_object('source','formal_close','closed_by',c.closed_by,'request_key',NEW.request_key,'assignee_user_id',i.assignee_user_id));
   UPDATE public.logistics_incident_detections SET present=false,cleared_at=v_now
     WHERE account_id=NEW.account_id AND incident_id=i.id AND present;
 END LOOP;
 UPDATE public.shalom_no_pickup_detections SET cleared_at=v_now,cleared_reason='closed'
   WHERE account_id=NEW.account_id AND order_id=NEW.order_id AND cleared_at IS NULL;
 RETURN NEW;
END;
$$;

ALTER TABLE public.conversation_routing_events DROP CONSTRAINT conversation_routing_events_reason_check;
ALTER TABLE public.conversation_routing_events ADD CONSTRAINT conversation_routing_events_reason_check
 CHECK(reason IN ('order_confirmed','derived_to_commercial','backfill','logistics_completed','order_finalized_grace_elapsed','order_admin_closed','order_admin_reopened'));

CREATE FUNCTION public.fin06_reopen(p_account uuid,p_actor uuid,p_order uuid,p_request uuid,p_expected_generation integer,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path='' AS $$
DECLARE v_name text; v_gen integer; v_reason text:=nullif(btrim(p_reason),''); v_now timestamptz:=clock_timestamp();
 e public.fin06_order_events%ROWTYPE; prev public.fin06_order_events%ROWTYPE; s public.order_shipments%ROWTYPE;
 r public.conversation_routing%ROWTYPE; v_conv uuid; v_tracking text:='unchanged'; v_routing text:='unchanged'; v_result jsonb;
BEGIN
 v_name:=public.order_logistics_actor(p_account,p_actor);
 IF NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.account_id=p_account AND p.user_id=p_actor AND p.operational_role='supervisor') THEN
   RAISE EXCEPTION 'supervisor_required' USING ERRCODE='42501';
 END IF;
 PERFORM public.order_logistics_require_order(p_account,p_order);
 IF p_request IS NULL OR p_expected_generation IS NULL OR v_reason IS NULL OR char_length(v_reason)>500 OR p_reason ~ '[[:cntrl:]]' THEN
   RETURN jsonb_build_object('ok',false,'reason','reason_required');
 END IF;
 PERFORM public.order_logistics_lock(p_order);
 PERFORM public.order_payments_lock(p_order);
 PERFORM public.order_shipments_lock(p_order);
 IF NOT pg_try_advisory_xact_lock(hashtextextended('fin04_audit:'||p_order::text,0)) THEN RAISE EXCEPTION 'formal_close_concurrent_retry' USING ERRCODE='40001'; END IF;
 v_gen:=public.fin06_generation(p_account,p_order);
 SELECT * INTO e FROM public.fin06_order_events x WHERE x.account_id=p_account AND x.request_key=p_request;
 IF FOUND THEN
   IF e.event_type<>'reopened' OR e.order_id<>p_order OR e.actor_id<>p_actor OR e.reason<>v_reason OR e.generation<>p_expected_generation+1 THEN
     RETURN jsonb_build_object('ok',false,'reason','request_key_conflict');
   END IF;
   IF v_gen<>e.generation OR public.fin04_is_closed(p_account,p_order) THEN RETURN jsonb_build_object('ok',false,'reason','stale'); END IF;
   RETURN e.result || jsonb_build_object('changed',false,'replayed',true);
 END IF;
 IF v_gen<>p_expected_generation THEN RETURN jsonb_build_object('ok',false,'reason','stale'); END IF;
 IF NOT public.fin04_is_closed(p_account,p_order) THEN RETURN jsonb_build_object('ok',false,'reason','not_closed'); END IF;
 IF EXISTS(SELECT 1 FROM public.order_cancellations c WHERE c.account_id=p_account AND c.order_id=p_order)
 OR EXISTS(SELECT 1 FROM public.confirmed_order_list_exclusions x WHERE x.account_id=p_account AND x.order_id=p_order) THEN
   RETURN jsonb_build_object('ok',false,'reason','order_unavailable');
 END IF;
 SELECT * INTO prev FROM public.fin06_order_events x WHERE x.account_id=p_account AND x.order_id=p_order AND x.generation=v_gen AND x.event_type='closed';
 SELECT o.conversation_id INTO v_conv FROM public.order_confirmations o WHERE o.id=p_order AND o.account_id=p_account;
 SELECT * INTO s FROM public.order_shipments x WHERE x.account_id=p_account AND x.order_id=p_order FOR UPDATE;
 -- Decide effects before append. No guide creation, no reset of sent/uncertain notices, no payment mutation.
 IF s.id IS NOT NULL AND s.tracking_state='stopped' AND s.stop_reason='formal_close'
   AND prev.shipment_id=s.id AND prev.identifier_version=s.identifier_version
   AND prev.previous_tracking_state IN ('active','requires_attention')
   AND s.logistic_status IS DISTINCT FROM 'delivered' AND s.suspended_at IS NULL
   AND EXISTS(SELECT 1 FROM public.order_shipment_settings t WHERE t.account_id=p_account AND t.shalom_tracking_enabled)
   AND NOT EXISTS(SELECT 1 FROM public.order_tracking_modes t WHERE t.account_id=p_account AND t.order_id=p_order AND t.tracking_mode='manual')
   AND NOT EXISTS(SELECT 1 FROM public.order_manual_deliveries d WHERE d.account_id=p_account AND d.order_id=p_order)
 THEN v_tracking:=prev.previous_tracking_state; END IF;
 IF v_conv IS NOT NULL THEN
   SELECT * INTO r FROM public.conversation_routing x WHERE x.account_id=p_account AND x.conversation_id=v_conv FOR UPDATE;
   IF r.stage='commercial' AND prev.routing_result='returned' AND prev.conversation_id=v_conv AND prev.routing_version=r.version THEN
     v_routing:='returned_to_logistics';
   ELSIF r.stage IN ('logistics','shared') THEN v_routing:='already_operational';
   ELSE v_routing:='review_routing'; END IF;
 END IF;
 v_result:=jsonb_build_object('ok',true,'changed',true,'replayed',false,'generation',v_gen+1,'tracking',v_tracking,'routing',v_routing);
 INSERT INTO public.fin06_order_events(account_id,order_id,generation,event_type,actor_id,actor_name,request_key,reason,conversation_id,routing_version,routing_result,result)
 VALUES(p_account,p_order,v_gen+1,'reopened',p_actor,v_name,p_request,v_reason,v_conv,r.version,v_routing,v_result);
 IF v_tracking IN ('active','requires_attention') THEN
   UPDATE public.order_shipments SET tracking_state=v_tracking,stop_reason=NULL,stopped_by=NULL,stopped_at=NULL,
     next_poll_at=CASE WHEN v_tracking='active' THEN v_now ELSE NULL END,claim_token=NULL,lease_until=NULL,updated_at=v_now WHERE id=s.id;
   -- Token invalidation, not a guide change: do NOT increment identifier_version or recreate arrival episodes.
 END IF;
 IF v_routing='returned_to_logistics' THEN
   UPDATE public.conversation_routing SET stage='logistics',updated_at=v_now,updated_by=p_actor,version=version+1 WHERE account_id=p_account AND conversation_id=v_conv;
   INSERT INTO public.conversation_routing_events(account_id,conversation_id,from_stage,to_stage,reason,actor_user_id,actor_name,order_id)
   VALUES(p_account,v_conv,'commercial','logistics','order_admin_reopened',p_actor,v_name,p_order);
 END IF;
 RETURN v_result;
END;
$$;
ALTER FUNCTION public.fin06_reopen(uuid,uuid,uuid,uuid,integer,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.fin06_reopen(uuid,uuid,uuid,uuid,integer,text) FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.fin06_reopen(uuid,uuid,uuid,uuid,integer,text) TO service_role;
CREATE OR REPLACE FUNCTION public.return_finalized_conversations(p_now TIMESTAMPTZ DEFAULT now(), p_grace_minutes INTEGER DEFAULT 10, p_limit INTEGER DEFAULT 100, p_account UUID DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  r RECORD;
  t RECORD;
  v_stage TEXT;
  v_version INTEGER;
  v_group_max TIMESTAMPTZ;
  v_state TEXT;
  v_returned INTEGER := 0;
  v_skipped INTEGER := 0;
  v_deferred INTEGER := 0;
  v_payments_on BOOLEAN;
BEGIN
  IF p_grace_minutes IS NULL OR p_grace_minutes < 0 OR p_limit IS NULL OR p_limit < 1 THEN RAISE EXCEPTION 'invalid_request' USING ERRCODE = '22023'; END IF;

  -- (a) orders WITHOUT a conversation: nothing to return (recorded, as before)
  WITH done AS (
    UPDATE public.order_finalizations f SET return_state = 'skipped_no_conversation', return_at = p_now
      FROM public.order_confirmations o, public.order_integration_settings s
     WHERE o.id = f.order_id AND o.account_id = f.account_id AND o.conversation_id IS NULL AND s.account_id = f.account_id AND s.logistics_mvp_enabled
       AND f.return_state = 'pending' AND f.cleared_at IS NULL AND f.finalized_at + make_interval(mins => p_grace_minutes) <= p_now AND (p_account IS NULL OR f.account_id = p_account)
    RETURNING f.order_id
  ) SELECT count(*) INTO v_skipped FROM done;

  -- (b) one decision per CONVERSATION
  FOR r IN
    SELECT DISTINCT o.conversation_id, f.account_id
      FROM public.order_finalizations f
      JOIN public.order_confirmations o ON o.id = f.order_id AND o.account_id = f.account_id
      JOIN public.order_integration_settings s ON s.account_id = f.account_id AND s.logistics_mvp_enabled
     WHERE f.return_state = 'pending' AND f.cleared_at IS NULL AND o.conversation_id IS NOT NULL AND (p_account IS NULL OR f.account_id = p_account)
     LIMIT p_limit
  LOOP
    -- the SAME lock the derive / confirm paths take (serializes two workers and any human action)
    SELECT c.stage, c.version INTO v_stage, v_version FROM public.conversation_routing c WHERE c.conversation_id = r.conversation_id AND c.account_id = r.account_id FOR UPDATE;
    v_stage := CASE WHEN FOUND THEN v_stage ELSE NULL END;

    -- the live finalizations of this conversation (returned ones count: they ARE finalized) and the LAST required one
    SELECT max(f.finalized_at) INTO v_group_max
      FROM public.order_finalizations f JOIN public.order_confirmations o ON o.id = f.order_id AND o.account_id = f.account_id
     WHERE o.conversation_id = r.conversation_id AND o.account_id = r.account_id AND f.cleared_at IS NULL;

    SELECT COALESCE((SELECT ps.order_payments_enabled FROM public.order_payment_settings ps WHERE ps.account_id = r.account_id), FALSE) INTO v_payments_on;
    -- a relevant (tracked) order of the chat WITHOUT a live finalization is still operative: the conversation stays where it is
    IF v_payments_on AND EXISTS (
      SELECT 1 FROM public.order_confirmations o2
       WHERE o2.conversation_id = r.conversation_id AND o2.account_id = r.account_id
         AND NOT public.fin04_is_closed(o2.account_id,o2.id)
         AND EXISTS (SELECT 1 FROM public.order_financials fin WHERE fin.order_id = o2.id)
         AND NOT EXISTS (SELECT 1 FROM public.order_finalizations ff WHERE ff.order_id = o2.id AND ff.cleared_at IS NULL)
    ) THEN
      v_deferred := v_deferred + 1;
      CONTINUE;
    END IF;
    IF v_group_max + make_interval(mins => p_grace_minutes) > p_now THEN CONTINUE; END IF;

    -- the pending rows of the group (re-read under the lock: another worker may have resolved them)
    SELECT f.order_id, f.routing_version_at INTO t
      FROM public.order_finalizations f JOIN public.order_confirmations o ON o.id = f.order_id AND o.account_id = f.account_id
     WHERE o.conversation_id = r.conversation_id AND o.account_id = r.account_id AND f.return_state = 'pending' AND f.cleared_at IS NULL
     ORDER BY f.finalized_at DESC, f.order_id LIMIT 1 FOR UPDATE OF f;
    IF NOT FOUND THEN CONTINUE; END IF;

    IF v_stage IS DISTINCT FROM 'logistics' THEN
      v_state := 'skipped_not_logistics';
    ELSIF v_version IS DISTINCT FROM t.routing_version_at THEN
      v_state := 'skipped_routing_changed';       -- a more recent routing decision exists: never overwritten
    ELSE
      UPDATE public.conversation_routing SET stage = 'commercial', updated_at = p_now, updated_by = NULL, version = version + 1 WHERE conversation_id = r.conversation_id AND account_id = r.account_id;
      INSERT INTO public.conversation_routing_events (account_id, conversation_id, from_stage, to_stage, reason, actor_user_id, actor_name, order_id)
      VALUES (r.account_id, r.conversation_id, 'logistics', 'commercial', 'order_finalized_grace_elapsed', NULL, 'system', t.order_id);
      v_state := 'returned';
    END IF;
    UPDATE public.order_finalizations f SET return_state = v_state, return_at = p_now
     WHERE f.return_state = 'pending' AND f.cleared_at IS NULL
       AND f.order_id IN (SELECT o.id FROM public.order_confirmations o WHERE o.conversation_id = r.conversation_id AND o.account_id = r.account_id);
    IF v_state = 'returned' THEN v_returned := v_returned + 1; ELSE v_skipped := v_skipped + 1; END IF;
  END LOOP;
  RETURN jsonb_build_object('returned', v_returned, 'skipped', v_skipped, 'deferred', v_deferred);
END;
$$;
COMMIT;
