-- Rollback of 20270226000000_bsuid_scheduled_messages. Deploy the previous image first: the new one asks these functions.
-- Scheduled messages and contacts are untouched. The authorization records are dropped (the audit rows of contact_identity_audit stay).
\set ON_ERROR_STOP on
BEGIN;
DROP FUNCTION IF EXISTS public.bsuid_scheduled_send_check(uuid, uuid, uuid, uuid, uuid, text, text, text);
DROP FUNCTION IF EXISTS public.bsuid_scheduled_authorize(uuid, uuid, uuid, integer);
DROP FUNCTION IF EXISTS public.bsuid_scheduled_eligible(uuid, uuid);
DROP TABLE IF EXISTS public.bsuid_scheduled_authorizations;
ALTER TABLE public.bsuid_pilot_scopes
  DROP COLUMN IF EXISTS agents_scheduled_messages_enabled,
  DROP COLUMN IF EXISTS max_scheduled_per_contact_hour,
  DROP COLUMN IF EXISTS max_scheduled_per_hour;
COMMIT;
