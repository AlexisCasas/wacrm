-- Synthetic production-shaped rows, written BEFORE Phase 3: none of them may change by applying or rolling back Phase 3.
\set ON_ERROR_STOP on
DO $$
DECLARE u UUID := 'a1000000-0000-4000-8000-000000000001'; a UUID; c UUID := gen_random_uuid(); v UUID := gen_random_uuid(); o UUID := gen_random_uuid();
BEGIN
  SELECT account_id INTO a FROM public.profiles WHERE user_id = u;
  INSERT INTO public.contacts (id, user_id, account_id, phone, name) VALUES (c, u, a, '51900000001', 'Sintetico');
  INSERT INTO public.conversations (id, user_id, account_id, contact_id) VALUES (v, u, a, c);
  INSERT INTO public.messages (conversation_id, sender_type, content_type, content_text) VALUES (v, 'customer', 'text', 'hola');
  INSERT INTO public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key)
    VALUES (o, a, v, 'Sintetico', '900000000', 'Producto', 1, 100, 'Lima', 'V', 'V', 'rollback-seed');
  INSERT INTO public.order_payments (id, account_id, order_id, request_key, amount, kind, paid_at, status, registered_by_name, registered_at)
    VALUES (gen_random_uuid(), a, o, 'rollback-pay', 10, 'advance', now(), 'recorded', 'synthetic', now());
  INSERT INTO public.notifications (account_id, user_id, type, conversation_id, contact_id, title)
    VALUES (a, u, 'conversation_assigned', v, c, 'synthetic');
END $$;
