-- Logistics + Cobranza state filters for "Pedidos confirmados" and the Inbox (PROPOSED: not applied to production).
--
-- Single source of truth for the user-facing order state. Nothing is stored: every function is a STABLE SECURITY INVOKER read model over
-- order_confirmations / order_logistics / order_shipments / order_financials / conversations, so row-level security of the CALLER applies to every
-- table (no service role, no SECURITY DEFINER). The only gate added on top is order_logistics_access(): a caller that does not work the logistics
-- stage (commercial, viewer, no area, flag OFF) gets an empty result, never a "Confirmado" default computed from rows RLS hides from them.
--
-- State precedence (first match wins):
--   finalized      shipment.logistic_status = 'delivered' (or tracking_state = 'delivered')
--   not_found      shipment.tracking_state = 'requires_attention' AND last_error_kind = 'order' AND last_error_code in ('not_found','order_not_available')
--   at_destination shipment.logistic_status = 'at_destination'
--   in_transit     shipment.logistic_status = 'in_transit'
--   processed      shipment.logistic_status = 'at_origin' OR order_logistics.status in (voucher_validated, packing, ready_for_dispatch)
--   confirmed      everything else (no shipment, no logistics row or pending_voucher)
--
-- Conversation <-> order: orders are linked through the contact (conversations are unique per (account_id, contact_id)); order.conversation_id is
-- only used to find the contact when the order has none (it can be stale and point to another conversation).
-- Only conversations the caller can see (RLS) take part, so a chip can never be attached to a chat the user cannot open.
-- A conversation with several orders is represented by ONE order, chosen deterministically:
--   1. orders that are not "finalized" before finalized ones, 2. most recent confirmed_at, 3. highest id.
-- Both the chip and the filter use that same order, so a chip and the filter that selects it can never disagree.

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

comment on function public.order_ui_status(text, text, text, text, text) is
  'User-facing order state (confirmed|processed|in_transit|at_destination|not_found|finalized). Single mapping shared by Pedidos confirmados and the Inbox.';

-- Pedidos confirmados: the orders of the account in one state, optionally narrowed by Cobranza (same semantics as the existing filter: "balance" =
-- unpaid or partially paid; an order without a financial row never matches a Cobranza filter). Returns whole order rows so PostgREST keeps the
-- search, the keyset cursor, the ordering and the limit working on top of it. Cobranza is a parameter (not an embedded-resource filter) because
-- PostgREST rejects a filter on an embedded resource when the source is a function call.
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
     and public.order_logistics_access(p_account_id)
     and public.order_ui_status(l.status, s.logistic_status, s.tracking_state, s.last_error_kind, s.last_error_code) = p_status
     and (
       p_financial is null
       or (p_financial = 'balance' and f.financial_status in ('unpaid', 'partially_paid'))
       or (p_financial <> 'balance' and f.financial_status = p_financial)
     )
$$;

-- Inbox: one representative order per conversation (see the rule above) with its state and Cobranza status. p_conversation_ids narrows the work
-- to the conversations on screen (chips); NULL = every conversation of the account that has an order (filters).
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

-- Inbox filters: the conversations whose representative order matches the state and/or the Cobranza status (NULL = no restriction on that axis).
-- Returns whole conversation rows so the Inbox keeps its embeds, its ordering, its paging and every search branch on top of it.
create or replace function public.inbox_conversations_by_order_state(
  p_account_id uuid,
  p_status text default null,
  p_financial text default null
) returns setof public.conversations
language sql
stable
as $$
  select c.*
    from public.conversations c
    join public.inbox_conversation_order_states(p_account_id) s on s.conversation_id = c.id
   where c.account_id = p_account_id
     and (p_status is null or s.ui_status = p_status)
     and (
       p_financial is null
       or (p_financial = 'balance' and s.financial_status in ('unpaid', 'partially_paid'))
       or (p_financial <> 'balance' and s.financial_status = p_financial)
     )
$$;

revoke all on function public.order_ui_status(text, text, text, text, text) from public, anon;
revoke all on function public.confirmed_orders_by_ui_status(uuid, text, text) from public, anon;
revoke all on function public.inbox_conversation_order_states(uuid, uuid[]) from public, anon;
revoke all on function public.inbox_conversations_by_order_state(uuid, text, text) from public, anon;
grant execute on function public.order_ui_status(text, text, text, text, text) to authenticated, service_role;
grant execute on function public.confirmed_orders_by_ui_status(uuid, text, text) to authenticated, service_role;
grant execute on function public.inbox_conversation_order_states(uuid, uuid[]) to authenticated, service_role;
grant execute on function public.inbox_conversations_by_order_state(uuid, text, text) to authenticated, service_role;

commit;
