-- Reference taken inside the SAME snapshot as pg_dump; the restore test runs this file again and compares line by line.
SELECT 'orders|' || count(*) FROM public.order_confirmations;
SELECT 'order_items|' || count(*) FROM public.order_confirmation_items;
SELECT 'order_financials|' || count(*) FROM public.order_financials;
SELECT 'order_payments|' || count(*) FROM public.order_payments;
SELECT 'order_shipments|' || count(*) FROM public.order_shipments;
SELECT 'order_logistics|' || count(*) FROM public.order_logistics;
SELECT 'order_documents|' || count(*) FROM public.order_documents;
SELECT 'contacts|' || count(*) FROM public.contacts;
SELECT 'conversations|' || count(*) FROM public.conversations;
SELECT 'messages|' || count(*) FROM public.messages;
SELECT 'accounts|' || count(*) FROM public.accounts;
SELECT 'auth_users|' || count(*) FROM auth.users;
SELECT 'storage_objects|' || count(*) FROM storage.objects;
SELECT 'rls_policies|' || count(*) FROM pg_policies WHERE schemaname IN ('public', 'storage');
SELECT 'public_functions|' || count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public';
SELECT 'public_triggers|' || count(*) FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND NOT t.tgisinternal;
SELECT 'fingerprint_until_28nov|' || md5(coalesce(string_agg(id::text || '|' || extract(epoch FROM confirmed_at)::text || '|' || price::text || '|' || order_status || '|' || delivery_status, ',' ORDER BY id), ''))
  FROM public.order_confirmations WHERE confirmed_at < '2026-11-29 05:00+00';
