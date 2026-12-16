-- ROS-09A rollback. Preferred: only switch the feature off (immediate, no schema change, keeps the audit trail):
--   UPDATE public.flow_deferred_destination_settings SET enabled = false WHERE account_id = '<account>';
-- Full removal (only after the previous application image is running):
BEGIN;
DROP FUNCTION IF EXISTS public.flow_deferred_destination_claim(uuid, uuid);
DROP INDEX IF EXISTS public.flow_runs_deferred_destination_once;
DROP TABLE IF EXISTS public.flow_deferred_destinations;
DROP TABLE IF EXISTS public.flow_deferred_destination_settings;
COMMIT;
