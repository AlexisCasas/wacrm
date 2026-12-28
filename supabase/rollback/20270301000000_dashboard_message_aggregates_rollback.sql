-- Removes the two dashboard aggregates. Deploy the previous application first: the current dashboard calls them.
BEGIN;
SET LOCAL lock_timeout = '3s';
DROP FUNCTION IF EXISTS public.dashboard_message_series(timestamptz, text);
DROP FUNCTION IF EXISTS public.dashboard_response_time(timestamptz, text);
NOTIFY pgrst, 'reload schema';
COMMIT;
