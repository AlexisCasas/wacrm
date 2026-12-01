-- ORD-CANCEL-UI-01: per-account exclusion of an order from the "Pedidos confirmados" LIST only. This is NOT a cancellation: no order, item, payment,
-- logistics, shipment, conversation or contact row is read for writing, changed or deleted. Additive and inert until a row is inserted.
-- The only reader besides the list route is public.confirmed_orders_by_ui_status (used by that same route). The Inbox functions are not touched.
--
-- The primary key is a surrogate on purpose: a key made of (account_id, order_id) next to foreign keys could make PostgREST infer a new
-- many-to-many relationship and turn existing embeds ambiguous. The only foreign key is the composite one to the order of the SAME account.

begin;

create table if not exists public.confirmed_order_list_exclusions (
  id uuid primary key default gen_random_uuid(),
  account_id uuid not null,
  order_id uuid not null,
  excluded_by uuid not null,
  excluded_at timestamptz not null default clock_timestamp(),
  constraint confirmed_order_list_exclusions_one_per_order unique (account_id, order_id),
  constraint confirmed_order_list_exclusions_order_fk foreign key (order_id, account_id)
    references public.order_confirmations (id, account_id) on delete cascade
);

comment on table public.confirmed_order_list_exclusions is
  'Orders hidden from the Confirmed Orders list only (with actor and date). Not a cancellation; delete the row to show the order again.';

alter table public.confirmed_order_list_exclusions enable row level security;
revoke all on public.confirmed_order_list_exclusions from public, anon, authenticated, service_role;
grant select on public.confirmed_order_list_exclusions to authenticated;
grant select, insert on public.confirmed_order_list_exclusions to service_role;

drop policy if exists confirmed_order_list_exclusions_select on public.confirmed_order_list_exclusions;
create policy confirmed_order_list_exclusions_select on public.confirmed_order_list_exclusions
  for select using (public.is_account_member(account_id, 'agent'::public.account_role_enum));

-- Same function as 20261206000002 plus the NOT EXISTS, so the exclusion applies before the keyset page is cut. Grants are kept by REPLACE.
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

commit;
