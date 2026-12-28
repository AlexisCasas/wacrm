-- The two dashboard aggregates walked idx_messages_created_at row by row: about 890,000 block accesses per call in production, with
-- shared_buffers far smaller than messages, so their time depended on what the operating system had cached and could pass the 8 s limit.
-- Without plain index scans they read each heap page once (bitmap scan). Same figures; only these two functions are affected.
-- CREATE OR REPLACE of either function drops this setting: a later redefinition must declare it again.
BEGIN;
SET LOCAL lock_timeout = '3s';

ALTER FUNCTION public.dashboard_message_series(timestamptz, text) SET enable_indexscan = off;
ALTER FUNCTION public.dashboard_response_time(timestamptz, text) SET enable_indexscan = off;

COMMIT;
