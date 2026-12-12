-- Fixture of the F3 browser QA (disposable database, synthetic data): one candidate in the shape the identification records, inserted directly
-- (nothing outside the SQL suites may call the identification). Variables: order_id, actor_id, actor_name.
INSERT INTO public.recovery_candidates (account_id, order_id, shipment_id, identifier_version, destination_episode, guide_hash, guide_masked, reason, location,
  rules_version, evidence, blockers, identified_by, identified_by_name, identified_by_role, identified_at)
SELECT account_id, order_id, id, identifier_version, destination_episode, left(md5(tracking_number || '|' || tracking_code), 12), '****' || right(tracking_number, 4),
  'no_pickup', 'at_destination', 1, jsonb_build_object('tracking_state', tracking_state, 'pickup_state', pickup_state, 'shipment_status', 'at_destination'),
  ARRAY['business_rules_pending'], :'actor_id'::uuid, :'actor_name', 'logistics', now()
FROM public.order_shipments WHERE order_id = :'order_id'::uuid;
