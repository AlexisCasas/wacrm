-- Safe at any time: the engine falls back to its in-process registry when the functions are missing. Deploying order does not matter.
BEGIN;
DROP FUNCTION IF EXISTS public.flow_turn_acquire(uuid, uuid, uuid, integer);
DROP FUNCTION IF EXISTS public.flow_turn_renew(uuid, uuid, uuid, integer);
DROP FUNCTION IF EXISTS public.flow_turn_release(uuid, uuid, uuid);
DROP TABLE IF EXISTS public.flow_contact_turns;
COMMIT;
