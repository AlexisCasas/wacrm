-- Fixture of the F3 browser QA (disposable database, synthetic data): one AUD-05 incident produced by the real detector, so the inbox and its
-- history are exercised with it. The 24 hours are a TEST value, not an approved deadline; the rule is switched off again right after.
-- Variables: account_id, order_id.
UPDATE public.order_confirmations SET confirmed_at = now() - interval '10 days' WHERE id = :'order_id'::uuid;
UPDATE public.logistics_incident_settings SET detect_from = now() - interval '15 days' WHERE account_id = :'account_id'::uuid;
INSERT INTO public.logistics_policy_rules (account_id, type_code, enabled, threshold_hours, approved_by_name, approval_reference)
VALUES (:'account_id'::uuid, 'AUD-05', TRUE, 24, 'synthetic', 'TEST-ONLY');
SELECT public.run_logistics_policy_detection(:'account_id'::uuid, 'AUD-05');
UPDATE public.logistics_policy_rules SET enabled = FALSE WHERE account_id = :'account_id'::uuid;
UPDATE public.logistics_incident_settings SET detect_from = NULL WHERE account_id = :'account_id'::uuid;
