-- Fixture of the F3 browser QA (disposable database, synthetic data): one order confirmed 10 days ago (a confirmed order is immutable, so the
-- date is set on insert) and one AUD-05 incident of it produced by the real detector. The 24 hours are a TEST value, not an approved deadline;
-- the rule is switched off again right after. Variables: account_id, user_id.
WITH c AS (INSERT INTO public.contacts (user_id, account_id, phone, name) VALUES (:'user_id'::uuid, :'account_id'::uuid, '51999660099', 'Cliente Sin Avance') RETURNING id),
     v AS (INSERT INTO public.conversations (user_id, account_id, contact_id) SELECT :'user_id'::uuid, :'account_id'::uuid, id FROM c RETURNING id)
INSERT INTO public.order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name,
  confirmed_by_name, request_key, delivery_status, confirmed_at)
SELECT :'account_id'::uuid, id, 'Cliente Sin Avance', '900000000', 'Producto sintetico', 1, 60, 'Agencia sintetica', 'Vendedor', 'Vendedor',
  'f3-e2e-idle', 'held', now() - interval '10 days' FROM v;
UPDATE public.logistics_incident_settings SET detect_from = now() - interval '15 days' WHERE account_id = :'account_id'::uuid;
INSERT INTO public.logistics_policy_rules (account_id, type_code, enabled, threshold_hours, approved_by_name, approval_reference)
VALUES (:'account_id'::uuid, 'AUD-05', TRUE, 24, 'synthetic', 'TEST-ONLY');
SELECT public.run_logistics_policy_detection(:'account_id'::uuid, 'AUD-05');
UPDATE public.logistics_policy_rules SET enabled = FALSE WHERE account_id = :'account_id'::uuid;
UPDATE public.logistics_incident_settings SET detect_from = NULL WHERE account_id = :'account_id'::uuid;
