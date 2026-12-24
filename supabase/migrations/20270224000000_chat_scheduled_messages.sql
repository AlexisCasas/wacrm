-- ============================================================
-- 20270224000000_chat_scheduled_messages  (CHAT-SCHEDULED-MSG-01)
--
-- A scheduled message can now be prepared from a chat that has no order: order_id becomes optional. Nothing else changes:
-- the message still belongs to one conversation and one contact, and the same worker, window check and audit apply.
-- ROLLBACK: supabase/release/chat-scheduled-messages-rollback.sql
-- ============================================================
set lock_timeout = '5s';
alter table public.order_scheduled_messages alter column order_id drop not null;
reset lock_timeout;
