-- One line per table: row count and a digest of every row. The new column is excluded so that before/after the migration and activation compare.
\set ON_ERROR_STOP on
select format($f$select '%1$s' || '|' || count(*) || '|' || md5(coalesce(string_agg(md5(j), '' order by md5(j)), '')) from (select (to_jsonb(t) - 'confirmed_orders_visible_from')::text j from public.%1$I t) x$f$, tablename)
  from pg_tables where schemaname = 'public'
   and tablename in ('accounts','order_confirmations','order_confirmation_items','order_financials','order_payments','order_payment_events','order_payment_settings',
                     'order_shipments','order_shipment_events','order_shipment_settings','order_logistics','order_logistics_events','order_documents','order_integration_settings',
                     'order_finalizations','order_cancellations','order_edits','conversations','conversation_routing','messages','contacts','notifications')
 order by tablename
\gexec
