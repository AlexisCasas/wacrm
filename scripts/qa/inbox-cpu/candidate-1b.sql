-- Candidate 1B (QA only, not applied anywhere): index that serves the Inbox ordering. Production would run it CONCURRENTLY, outside a transaction.
create index if not exists conversations_account_last_message_idx on public.conversations (account_id, last_message_at desc, id);
