-- Rollback of 20270224000000_chat_scheduled_messages. Deploy the previous image first.
-- DELETES the messages scheduled from a chat (sent ones stay in the chat history); their audio files are queued for removal.
\set ON_ERROR_STOP on
BEGIN;
DELETE FROM public.order_scheduled_messages WHERE order_id IS NULL;
ALTER TABLE public.order_scheduled_messages ALTER COLUMN order_id SET NOT NULL;
COMMIT;
