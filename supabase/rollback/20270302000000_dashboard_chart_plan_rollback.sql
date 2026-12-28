-- Puts the two dashboard aggregates back on the planner's default. No data involved.
BEGIN;
SET LOCAL lock_timeout = '3s';

ALTER FUNCTION public.dashboard_message_series(timestamptz, text) RESET enable_indexscan;
ALTER FUNCTION public.dashboard_response_time(timestamptz, text) RESET enable_indexscan;

COMMIT;
