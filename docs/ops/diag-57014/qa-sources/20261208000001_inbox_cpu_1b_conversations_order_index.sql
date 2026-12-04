-- INBOX-CPU-1B: index that serves the Inbox list ordering (account_id, last_message_at DESC, id).
--
-- NOT TRANSACTIONAL ON PURPOSE: CREATE INDEX CONCURRENTLY cannot run inside a transaction block, so this file holds exactly ONE statement
-- and no BEGIN/COMMIT. Apply it with scripts/qa/inbox-cpu-1b/apply.sh (see docs/ops/INBOX-CPU-1B.md), never with `psql --single-transaction`.
--
-- No IF NOT EXISTS on purpose: if an INVALID leftover with this name exists (a cancelled earlier attempt), a silent skip would leave the
-- Inbox without a usable index. The statement must fail loudly instead; the procedure removes the leftover first (DROP INDEX CONCURRENTLY).
-- No data is read or changed. No policy, function or table definition changes.
create index concurrently idx_conversations_account_last_message_id
  on public.conversations (account_id, last_message_at desc, id);
