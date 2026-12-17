-- FIN-FIX-03: administrative closure no longer depends on the voucher.
-- Only the voucher gate ('voucher_not_validated') is removed from order_admin_close_eligibility. Everything else is kept verbatim from 20270130000000:
-- Logistica/Supervisor of the account, order of the account, idempotency, cancelled / already-delivered refusals, the order lock, the routing return,
-- the audit row (order_admin_closures) and the SHALOM-LOAD-01 stop-tracking trigger. List exclusion stays presentation metadata (FIN-FIX-02).
-- close_order_administratively is redefined byte-for-byte as in 20270130000000: it already delegates eligibility to the function below, so it needs no change;
-- it is re-stated only so this migration is self-contained for rollback/reapply tests. No payment, delivery, amount or financial state is read for write.
-- 'voucher_validated' stays in the JSON as an informational field (backward compatible); it never blocks.
begin;

create or replace function public.order_admin_close_eligibility(p_account uuid, p_actor uuid, p_order uuid)
returns jsonb
language plpgsql
-- The existing actor/order guards are intentionally executable only by their owner.
-- Use the same narrowly granted server-only boundary as close_order_administratively;
-- both guards still execute before any data is returned. No helper grants are widened.
security definer
set search_path = public
as $$
declare
  v_role public.operational_role_enum;
  v_closed boolean;
  v_cancelled boolean;
  v_delivered boolean;
  v_voucher boolean;
  v_reason text;
begin
  perform public.order_logistics_actor(p_account, p_actor);
  select p.operational_role into v_role from public.profiles p where p.user_id = p_actor and p.account_id = p_account;
  if v_role is null or v_role not in ('logistics', 'supervisor') then
    raise exception 'forbidden' using errcode = '42501';
  end if;
  perform public.order_logistics_require_order(p_account, p_order);
  select
    exists (select 1 from public.order_admin_closures c where c.order_id = p_order and c.account_id = p_account),
    exists (select 1 from public.order_cancellations c where c.order_id = p_order and c.account_id = p_account),
    (exists (select 1 from public.order_shipments s where s.order_id = p_order and s.account_id = p_account and (s.logistic_status = 'delivered' or s.tracking_state = 'delivered'))
     or exists (select 1 from public.order_manual_deliveries d where d.order_id = p_order and d.account_id = p_account)),
    exists (select 1 from public.order_logistics l where l.order_id = p_order and l.account_id = p_account
      and l.status in ('voucher_validated', 'packing', 'ready_for_dispatch')
      and exists (select 1 from public.order_documents doc where doc.id = l.voucher_document_id and doc.account_id = l.account_id
        and doc.order_id = l.order_id and doc.kind = 'voucher' and doc.status = 'validated'))
    into v_closed, v_cancelled, v_delivered, v_voucher;
  v_reason := case when v_closed then 'already_closed' when v_cancelled then 'order_cancelled'
    when v_delivered then 'already_delivered' else null end;
  return jsonb_build_object('closed', v_closed, 'cancelled', v_cancelled, 'voucher_validated', v_voucher,
    'can_close', v_reason is null, 'reason', v_reason);
end;
$$;
alter function public.order_admin_close_eligibility(uuid, uuid, uuid) owner to postgres;
revoke all on function public.order_admin_close_eligibility(uuid, uuid, uuid) from public, anon, authenticated, service_role;
grant execute on function public.order_admin_close_eligibility(uuid, uuid, uuid) to service_role;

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
  v_eligibility jsonb;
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

  -- Re-evaluate under the existing order lock; GET is advisory, never authority for a write.
  v_eligibility := public.order_admin_close_eligibility(p_account, p_actor, p_order);
  if (v_eligibility->>'closed')::boolean then
    return jsonb_build_object('ok', true, 'changed', false);
  end if;
  if (v_eligibility->>'can_close')::boolean is distinct from true then
    return jsonb_build_object('ok', false, 'reason', coalesce(v_eligibility->>'reason', 'rejected'));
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
         and not exists (select 1 from public.order_admin_closures c2 where c2.order_id = o2.id)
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
alter function public.close_order_administratively(uuid, uuid, uuid) owner to postgres;
revoke all on function public.close_order_administratively(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.close_order_administratively(uuid, uuid, uuid) to service_role;

commit;
