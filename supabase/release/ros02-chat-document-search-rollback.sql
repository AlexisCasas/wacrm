-- ROS-02 rollback. Drops only what 20270205000000 created; messages, contacts and confirmed orders are untouched.
BEGIN;
SET LOCAL lock_timeout = '3s';
DROP TRIGGER IF EXISTS messages_capture_chat_documents ON public.messages;
DROP FUNCTION IF EXISTS public.search_chat_documents(uuid, text);
DROP FUNCTION IF EXISTS public.can_search_chat_documents(uuid);
DROP FUNCTION IF EXISTS public.backfill_chat_documents(uuid, timestamptz, timestamptz);
DROP FUNCTION IF EXISTS public.capture_chat_documents();
DROP FUNCTION IF EXISTS public.extract_chat_documents(text);
DROP TABLE IF EXISTS public.contact_chat_documents;
DROP TABLE IF EXISTS public.chat_document_search_settings;
COMMIT;
