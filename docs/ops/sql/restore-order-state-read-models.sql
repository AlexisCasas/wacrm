-- ONLY with explicit authorisation, when returning to an application older than option B: restores the two read models as they were after
-- 20261207000001. The new functions stay (unused) and no data is involved.
begin;
create or replace function public.order_ui_status(
  p_logistics_status text,
  p_shipment_logistic_status text,
  p_shipment_tracking_state text,
  p_shipment_error_kind text,
  p_shipment_error_code text
) returns text
language sql
immutable
parallel safe
as $$
  select case
    when p_shipment_logistic_status = 'delivered' or p_shipment_tracking_state = 'delivered' then 'finalized'
    when p_shipment_tracking_state = 'requires_attention'
         and p_shipment_error_kind = 'order'
         and p_shipment_error_code in ('not_found', 'order_not_available') then 'not_found'
    when p_shipment_logistic_status = 'at_destination' then 'at_destination'
    when p_shipment_logistic_status = 'in_transit' then 'in_transit'
    when p_shipment_logistic_status = 'at_origin'
         or p_logistics_status in ('voucher_validated', 'packing', 'ready_for_dispatch') then 'processed'
    else 'confirmed'
  end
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
     and public.order_ui_status(l.status, s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) = p_status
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
      union all
      -- Orders without a contact (exceptional): the conversation recorded on the order, when the caller can see it.
      select c.id, oc.id, oc.confirmed_at, oc.account_id, oc.contact_id
        from public.order_confirmations oc
        join public.conversations c on c.id = oc.conversation_id and c.account_id = oc.account_id
       where oc.account_id = p_account_id and oc.contact_id is null
    ) x0
    cross join lateral (
      select public.order_ui_status(l.status, s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) as ui_status,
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
