-- Schema and grants, checked only on disposable CI.
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='order_shipment_polls' and column_name='provider_code')
    or not exists (select 1 from information_schema.columns where table_schema='public' and table_name='order_shipment_polls' and column_name='queue_delay_ms' and data_type='bigint') then
    raise exception 'missing diagnostics';
  end if;
  if not has_function_privilege('service_role','public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, text, bigint, timestamptz)','EXECUTE')
    or has_function_privilege('authenticated','public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, text, bigint, timestamptz)','EXECUTE')
    or has_function_privilege('anon','public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, text, bigint, timestamptz)','EXECUTE')
    or not has_function_privilege('service_role','public.apply_shipment_poll(uuid, uuid, uuid, integer, timestamptz, timestamptz, text, text, integer, integer, text, jsonb, text, timestamptz, timestamptz, boolean, text, timestamptz)','EXECUTE') then
    raise exception 'poll RPC privilege mismatch';
  end if;
end $$;
