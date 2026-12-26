-- Rollback of 20270223000000_order_scheduled_messages. Switch the feature off first; this drops the scheduled messages and their audit trail.
-- The private bucket 'scheduled-audio' is left in place: remove its files through the Storage API if wanted.
\set ON_ERROR_STOP on
BEGIN;
DROP FUNCTION IF EXISTS public.claim_order_scheduled_messages(integer);
-- Present only with 20270226000000 (its foreign key points at the table below).
DROP TABLE IF EXISTS public.bsuid_scheduled_authorizations;
DROP TABLE IF EXISTS public.order_scheduled_message_events;
DROP TABLE IF EXISTS public.order_scheduled_messages;
DROP TABLE IF EXISTS public.order_scheduled_message_purges;
DROP TABLE IF EXISTS public.order_scheduled_message_settings;
DROP FUNCTION IF EXISTS public.order_scheduled_message_audit();
DROP FUNCTION IF EXISTS public.order_scheduled_message_queue_purge();
COMMIT;
