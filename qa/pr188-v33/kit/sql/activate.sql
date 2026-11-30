-- Planned activation (same statements as the operator script), run here against the disposable database only. psql -v account_id=<uuid>
\set ON_ERROR_STOP on
begin;
set local lock_timeout = '2s';
set local statement_timeout = '10s';
select set_config('wacrm.account_id', :'account_id', true);
do $activate$
declare n int;
begin
  update public.order_integration_settings set confirmed_orders_visible_from = '2026-11-29 05:00:00+00'
   where account_id = current_setting('wacrm.account_id')::uuid and logistics_mvp_enabled and confirmed_orders_visible_from is null;
  get diagnostics n = row_count;
  if n <> 1 then raise exception 'ABORT: expected 1 row, got %', n; end if;
  if (select count(*) from public.order_integration_settings where confirmed_orders_visible_from is not null) <> 1 then
    raise exception 'ABORT: another account has a cutoff';
  end if;
end $activate$;
commit;
