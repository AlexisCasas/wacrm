-- Read-only aggregated evidence, no personal data, no carrier queries.
begin read only;
select outcome, provider_code, count(*) as polls, count(*) filter (where applied) as applied,
       count(queue_delay_ms) as measured,
       round(avg(queue_delay_ms)/60000.0,2) as avg_delay_minutes,
       round(max(queue_delay_ms)/60000.0,2) as max_delay_minutes
  from public.order_shipment_polls
 where created_at >= now() - interval '24 hours'
 group by outcome, provider_code order by polls desc;
select count(*) as due_shipments,
       round(coalesce(extract(epoch from (now() - min(s.next_poll_at)))/60,0)::numeric,2) as oldest_due_minutes
  from public.order_shipments s
  join public.order_shipment_settings st on st.account_id=s.account_id and st.shalom_tracking_enabled
  join public.order_integration_settings i on i.account_id=s.account_id and i.logistics_mvp_enabled
 where s.tracking_state='active' and s.next_poll_at<=now()
   and not exists (select 1 from public.order_admin_closures c where c.account_id=s.account_id and c.order_id=s.order_id);
rollback;
