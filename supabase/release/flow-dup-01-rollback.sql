-- FLOW-DUP-01 rollback: removes only the duplication function. Flows already duplicated are ordinary draft flows and stay untouched.
-- (The frontend/API of the previous release does not call it, so dropping it is safe in any order.)
DROP FUNCTION IF EXISTS public.duplicate_flow_atomic(UUID, UUID, UUID);
