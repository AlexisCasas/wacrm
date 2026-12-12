-- ============================================================
-- 20270129000000_closed_order_stops_tracking  (SHALOM-LOAD-01)
--
-- Owner rule: an administratively closed order ("Finalizado" in the Pedidos screen) is presumed to be collected by the customer, so its Shalom
-- tracking is not worth the carrier load. Orders that are NOT closed keep being polled exactly as before.
--   1. AFTER INSERT trigger on order_admin_closures: stops the order's shipment (tracking_state 'stopped', stop_reason 'admin_closed',
--      next_poll_at/claim/lease cleared, open alerts resolved, 'tracking_stopped' event) in the SAME transaction as the closure, whichever path wrote it.
--      A delivered or already stopped shipment is left alone; an order without a shipment is a no-op. Money, messages and the closure are untouched.
--   2. claim_shipment_polls() (body of 20261223000000 verbatim) additionally skips shipments whose order is closed, as a second safety net.
-- Additive and idempotent: nothing is backfilled (the 63 existing cases were stopped once, by hand, with reason admin_closed_manual).
-- ============================================================
begin;

create or replace function public.order_admin_closure_stop_tracking() returns trigger
language plpgsql security definer set search_path = public as $f$
declare s public.order_shipments%rowtype;
begin
  perform public.order_shipments_lock(new.order_id);
  select * into s from public.order_shipments x where x.order_id = new.order_id and x.account_id = new.account_id for update;
  if not found or s.tracking_state in ('delivered', 'stopped') then
    return new;
  end if;
  update public.order_shipments
     set tracking_state = 'stopped', stop_reason = 'admin_closed', stopped_by = new.closed_by, stopped_at = clock_timestamp(),
         next_poll_at = null, claim_token = null, lease_until = null
   where id = s.id;
  perform public.order_shipments_resolve_alerts(new.account_id, new.order_id, 'stopped', new.closed_by, new.closed_by_name, s.identifier_version, clock_timestamp());
  perform public.order_shipments_log(new.account_id, new.order_id, 'tracking_stopped', s.logistic_status, null, s.identifier_version, new.closed_by, new.closed_by_name,
    jsonb_build_object('reason', 'admin_closed', 'previous_state', s.tracking_state));
  return new;
end;
$f$;
alter function public.order_admin_closure_stop_tracking() owner to postgres;
revoke all on function public.order_admin_closure_stop_tracking() from public, anon, authenticated, service_role;
drop trigger if exists order_admin_closure_stop_tracking on public.order_admin_closures;
create trigger order_admin_closure_stop_tracking after insert on public.order_admin_closures for each row execute function public.order_admin_closure_stop_tracking();

create or replace function public.claim_shipment_polls(
  p_limit integer default 5, p_lease_seconds integer default 600, p_order uuid default null, p_now timestamptz default now()
) returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_rows jsonb;
begin
  if p_limit is null or p_limit < 1 or p_limit > 50 or p_lease_seconds is null or p_lease_seconds < 5 then
    raise exception 'invalid_request' using errcode = '22023';
  end if;
  with picked as (
    select s.id, s.next_poll_at, s.next_poll_at - case when s.logistic_status in ('in_transit', 'at_destination') then interval '2 hours' else interval '0' end as priority_at
      from public.order_shipments s
      join public.order_shipment_settings st on st.account_id = s.account_id and st.shalom_tracking_enabled
      join public.order_integration_settings ois on ois.account_id = s.account_id and ois.logistics_mvp_enabled
     where s.tracking_state = 'active'
       and s.next_poll_at is not null and s.next_poll_at <= p_now
       and (s.lease_until is null or s.lease_until < p_now)
       and (st.credentials_paused_until is null or st.credentials_paused_until <= p_now)
       and (p_order is null or s.order_id = p_order)
       and not exists (select 1 from public.order_admin_closures c where c.order_id = s.order_id and c.account_id = s.account_id)
     order by priority_at, s.next_poll_at, s.id
     limit p_limit
     for update of s skip locked
  ), claimed as (
    update public.order_shipments s set claim_token = gen_random_uuid(), lease_until = p_now + make_interval(secs => p_lease_seconds)
      from picked where s.id = picked.id
    returning s.id, s.order_id, s.account_id, s.tracking_number, s.tracking_code, s.identifier_version, s.claim_token, s.first_failure_at,
              s.consecutive_failures, s.logistic_status
  )
  select coalesce(jsonb_agg(to_jsonb(c) - 'id' order by p.priority_at, p.next_poll_at, p.id), '[]'::jsonb) into v_rows from claimed c join picked p on p.id = c.id;
  return v_rows;
end;
$$;
alter function public.claim_shipment_polls(integer, integer, uuid, timestamptz) owner to postgres;
revoke all on function public.claim_shipment_polls(integer, integer, uuid, timestamptz) from public, anon, authenticated;
grant execute on function public.claim_shipment_polls(integer, integer, uuid, timestamptz) to service_role;

commit;
