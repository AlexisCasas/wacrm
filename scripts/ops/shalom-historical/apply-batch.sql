-- One supervised recovery batch (1-5 orders), all or nothing, through the official function.
-- psql -v account=<uuid> -v actor=<supervisor uuid> -v orders=<uuid,uuid,...> -f apply-batch.sql
-- Writes only order_shipments rows and their events. Aborts (nothing written) unless every order previews as eligible_register.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL lock_timeout = '2s';
SET LOCAL statement_timeout = '20s';
SELECT set_config('recovery.account', :'account', true) IS NOT NULL, set_config('recovery.actor', :'actor', true) IS NOT NULL,
       set_config('recovery.orders', :'orders', true) IS NOT NULL;
DO $$
DECLARE
  v_account uuid := current_setting('recovery.account')::uuid;
  v_actor uuid := current_setting('recovery.actor')::uuid;
  v_ids uuid[] := string_to_array(current_setting('recovery.orders'), ',')::uuid[];
  r jsonb;
  bad text;
BEGIN
  r := public.reconcile_shalom_historical_selected(v_account, v_actor, v_ids, false, now());
  SELECT string_agg(left(i ->> 'order_id', 8) || ':' || (i ->> 'outcome'), ', ') INTO bad
    FROM jsonb_array_elements(r -> 'items') i WHERE i ->> 'outcome' <> 'eligible_register';
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'batch_aborted_before_writing: %', bad; END IF;
  -- the official function does not look at administrative closures
  IF EXISTS (SELECT 1 FROM public.order_admin_closures c WHERE c.order_id = ANY (v_ids)) THEN
    RAISE EXCEPTION 'batch_aborted_before_writing: administratively closed order';
  END IF;
  r := public.reconcile_shalom_historical_selected(v_account, v_actor, v_ids, true, now());
  IF (r ->> 'ok') IS DISTINCT FROM 'true'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(r -> 'items') i WHERE i ->> 'outcome' <> 'registered') THEN
    RAISE EXCEPTION 'batch_aborted_rolled_back: %', r;
  END IF;
  RAISE NOTICE 'registered %', cardinality(v_ids);
END $$;
COMMIT;
