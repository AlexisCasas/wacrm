-- ORD-STATUS-UI-01, option B (approved by the Product Owner, 2026-12-01): through the LOGISTICS axis an order is "processed" only when BOTH hold:
--   1. its current voucher is validated (order_logistics.voucher_document_id points to a validated voucher), and
--   2. the customer voucher template (order_customer_template_dispatches, kind 'voucher') was sent successfully FOR THAT SAME voucher document.
-- "Sent" = the dispatch is 'sent' (accepted by WhatsApp and saved, or confirmed by a person after an uncertain send) and its message is not
-- reported 'failed' afterwards. claimed / sending / failed / uncertain do not count. A replaced voucher needs its own send.
-- Final rule (2026-12-01): the carrier's "registered" / "at origin" does NOT make an order processed by itself; it stays visible in the carrier
-- indicator. finalized > not_found > at_destination > in_transit keep their precedence and rules. Nothing is stored or backfilled: no table, row,
-- trigger or logistics status is touched, and nothing is sent. Only the mapping and the read models change.

begin;

-- SECURITY DEFINER so the answer is the same for every role that works the stage (a person who cannot open the chat must not see a different
-- state); it answers only a boolean and only to a caller with logistics access to that account.
create or replace function public.order_voucher_notice_sent(p_account_id uuid, p_order_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.order_logistics_access(p_account_id) and exists (
    select 1
      from public.order_logistics l
      join public.order_documents doc
        on doc.id = l.voucher_document_id and doc.account_id = l.account_id and doc.order_id = l.order_id
       and doc.kind = 'voucher' and doc.status = 'validated'
      join public.order_customer_template_dispatches d
        on d.account_id = l.account_id and d.order_id = l.order_id and d.voucher_document_id = l.voucher_document_id
       and d.kind = 'voucher' and d.status = 'sent'
      left join public.messages m on m.id = d.message_row_id
     where l.account_id = p_account_id and l.order_id = p_order_id
       and m.status is distinct from 'failed'
  )
$$;

-- The ONE place of the rule: the logistics status that counts for the user-facing state.
create or replace function public.order_state_logistics(p_account_id uuid, p_order_id uuid, p_logistics_status text)
returns text
language sql
stable
as $$
  select case
    when p_logistics_status in ('voucher_validated', 'packing', 'ready_for_dispatch')
      then case when public.order_voucher_notice_sent(p_account_id, p_order_id) then p_logistics_status end
    else p_logistics_status
  end
$$;

-- State of a page of orders for the "Pedidos confirmados" labels: the same expression as the filter and the Inbox. SECURITY INVOKER.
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

-- The mapping, without the carrier's at-origin branch (p_logistics_status arrives already filtered by order_state_logistics). Grants are kept.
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
    when p_logistics_status in ('voucher_validated', 'packing', 'ready_for_dispatch') then 'processed'
    else 'confirmed'
  end
$$;

-- Same read models as before, with the rule applied. Grants are kept by REPLACE.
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

revoke all on function public.order_voucher_notice_sent(uuid, uuid) from public, anon;
revoke all on function public.order_state_logistics(uuid, uuid, text) from public, anon;
revoke all on function public.order_ui_states(uuid, uuid[]) from public, anon;
grant execute on function public.order_voucher_notice_sent(uuid, uuid) to authenticated, service_role;
grant execute on function public.order_state_logistics(uuid, uuid, text) to authenticated, service_role;
grant execute on function public.order_ui_states(uuid, uuid[]) to authenticated, service_role;

commit;
