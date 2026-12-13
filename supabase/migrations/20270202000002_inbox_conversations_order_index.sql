-- Reconciliation with production (RELEASE-06A). INBOX-CPU-1B ordering index (commit 51f2e6d6), built CONCURRENTLY in production.
-- Production already has it: do not run this file there. On a new database a plain build is enough.
create index if not exists idx_conversations_account_last_message_id
  on public.conversations (account_id, last_message_at desc, id);
