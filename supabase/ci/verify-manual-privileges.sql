-- Synthetic, read-only catalog assertion for isolated GitHub SQL QA.
DO $guard_qa$
DECLARE
  guard_count integer;
BEGIN
  IF has_function_privilege('anon',
     'public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)', 'EXECUTE')
    OR has_function_privilege('authenticated',
     'public.transition_manual_carrier_status(uuid,uuid,uuid,text,text)', 'EXECUTE')
  THEN
    RAISE EXCEPTION 'MANUAL_GUARD_FAIL: manual status mutation exposed to browser roles';
  END IF;

  IF has_table_privilege('anon', 'public.order_manual_carrier_packaging', 'INSERT')
    OR has_table_privilege('authenticated', 'public.order_manual_carrier_packaging', 'INSERT')
    OR has_table_privilege('anon', 'public.order_tracking_modes', 'UPDATE')
    OR has_table_privilege('authenticated', 'public.order_tracking_modes', 'UPDATE')
  THEN
    RAISE EXCEPTION 'MANUAL_GUARD_FAIL: manual mode or packaging direct mutation exposed';
  END IF;

  RAISE NOTICE 'MANUAL_PRIVILEGES_PASS';
END;
$guard_qa$;
