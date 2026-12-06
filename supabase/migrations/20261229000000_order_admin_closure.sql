-- ============================================================
-- 20261229000000_order_admin_closure  (LOGISTICS-CLOSE-01, Mejora 4)
--
-- ADMINISTRATIVE closure of the logistics attention of an order ("Finalizar pedido" in the Inbox Logistica tab). It is NOT a physical delivery:
-- `delivered`, `order_manual_deliveries`, `order_finalizations` and every Shalom/Olva table are never read for write or changed here.
--   * order_admin_closures: one append-only row per order (PK order_id); service_role writes, logistics access reads.
--   * close_order_administratively(account, actor, order): Logistics/Supervisor of the account only (order_logistics_actor + role check), voucher validated,
--     not cancelled, not already closed (idempotent: changed=false), one transaction = closure row + return of the conversation to Comercial
--     (conversation_routing -> commercial, routing event) under the same locks as the existing routing paths. No message is sent.
--     The conversation is returned only when no OTHER operative order of that conversation remains (same protection as the PR-06 multi-order rule).
--   * Read models: order_ui_states, confirmed_orders_by_ui_status and inbox_conversation_order_states are replaced verbatim except that
--     order_ui_status(...) is wrapped by order_ui_status_closed(), which answers 'finalized' for an administratively closed order. order_ui_status() itself
--     (the physical-delivery mapping, also mirrored in TypeScript) is untouched, so no consumer of real delivery changes.
-- Additive: no existing row is updated; nothing is backfilled.
-- ============================================================
begin;

create table if not exists public.order_admin_closures (
  order_id uuid primary key,
  account_id uuid not null,
  closed_at timestamptz not null default clock_timestamp(),
  closed_by uuid not null,
  closed_by_name text not null,
  conversation_id uuid,
  routing_result text not null check (routing_result in ('returned', 'kept_other_orders', 'not_in_logistics', 'no_conversation')),
  constraint order_admin_closures_order_fk foreign key (order_id, account_id) references public.order_confirmations (id, account_id)
);
alter table public.order_admin_closures enable row level security;
revoke all on public.order_admin_closures from public, anon, authenticated;
grant select on public.order_admin_closures to authenticated;
grant all on public.order_admin_closures to service_role;
drop policy if exists order_admin_closures_select on public.order_admin_closures;
create policy order_admin_closures_select on public.order_admin_closures for select using (public.order_logistics_access(account_id));

create or replace function public.order_admin_closures_guard() returns trigger language plpgsql set search_path = public as $g$
begin
  raise exception 'order administrative closures are append-only' using errcode = '42501';
end;
$g$;
alter function public.order_admin_closures_guard() owner to postgres;
drop trigger if exists order_admin_closures_guard on public.order_admin_closures;
create trigger order_admin_closures_guard before update or delete on public.order_admin_closures for each row execute function public.order_admin_closures_guard();

-- One more audit reason for the routing event of this closure (the existing reasons are unchanged; existing rows already satisfy the wider check).
alter table public.conversation_routing_events drop constraint if exists conversation_routing_events_reason_check;
alter table public.conversation_routing_events add constraint conversation_routing_events_reason_check
  check (reason in ('order_confirmed', 'derived_to_commercial', 'backfill', 'logistics_completed', 'order_finalized_grace_elapsed', 'order_admin_closed'));

-- The ONLY place where "closed" turns the user-facing state into 'finalized' (display and filter); a pure wrapper, delivery logic is not involved.
create or replace function public.order_ui_status_closed(p_account_id uuid, p_order_id uuid, p_ui_status text)
returns text
language sql
stable
as $$
  select case when exists (select 1 from public.order_admin_closures c where c.order_id = p_order_id and c.account_id = p_account_id)
              then 'finalized' else p_ui_status end
$$;
revoke all on function public.order_ui_status_closed(uuid, uuid, text) from public, anon;
grant execute on function public.order_ui_status_closed(uuid, uuid, text) to authenticated, service_role;

-- The closure itself: one transaction (closure row + routing), Logistics/Supervisor only, idempotent.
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

-- Read models: identical to 20261207000002 except for the closure wrapper. Grants are kept by REPLACE.
create or replace function public.order_ui_states(p_account_id uuid, p_order_ids uuid[])
returns table (order_id uuid, ui_status text)
language sql
stable
as $$
  select oc.id,
         public.order_ui_status_closed(oc.account_id, oc.id, public.order_ui_status(public.order_state_logistics(oc.account_id, oc.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code))
    from public.order_confirmations oc
    left join public.order_logistics l on l.order_id = oc.id
    left join public.order_shipments s on s.order_id = oc.id
   where oc.account_id = p_account_id
     and oc.id = any (p_order_ids)
     and public.order_logistics_access(p_account_id)
$$;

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
     and public.order_ui_status_closed(oc.account_id, oc.id, public.order_ui_status(public.order_state_logistics(oc.account_id, oc.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code)) = p_status
     and (
       p_financial is null
       or (p_financial = 'balance' and f.financial_status in ('unpaid', 'partially_paid'))
       or (p_financial <> 'balance' and f.financial_status = p_financial)
     )
$$;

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
         /* cpu01+ */
         and (p_conversation_ids is null or oc.contact_id in (
           select request_c.contact_id from public.conversations request_c
            where request_c.account_id = p_account_id and request_c.id = any(p_conversation_ids)
         ))
         /* cpu01- */
      union all
      -- Orders without a contact (exceptional): the conversation recorded on the order, when the caller can see it.
      select c.id, oc.id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        join public.conversations c on c.id = oc.conversation_id and c.account_id = oc.account_id
       where oc.account_id = p_account_id and oc.contact_id is null
         /* cpu01+ */
         and (p_conversation_ids is null or oc.conversation_id = any(p_conversation_ids))
         /* cpu01- */
    ) x0
    cross join lateral (
      select public.order_ui_status_closed(o.account_id, o.id, public.order_ui_status(public.order_state_logistics(o.account_id, o.id, l.status), s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code)) as ui_status,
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

commit;
