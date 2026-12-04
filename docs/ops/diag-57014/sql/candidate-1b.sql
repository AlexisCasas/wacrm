-- Candidate 1B: the index. NOT APPLIED to production.
-- Proposed form (name used by the 1B migration on perf/inbox-cpu-1b-20261202; must run outside a transaction):
create index concurrently idx_conversations_account_last_message_id
  on public.conversations (account_id, last_message_at desc, id);
-- Rollback:
--   drop index concurrently if exists public.idx_conversations_account_last_message_id;
--
-- Benchmark form (name used by CI run 46802157018, non-concurrent, disposable database only):
--   create index if not exists conversations_account_last_message_idx on public.conversations (account_id, last_message_at desc, id);
--
-- Candidate 1C is NOT an index: it replaces the SELECT policy of public.conversations and adds two helper functions.
-- Exact SQL: scripts/qa/inbox-cpu/candidate-1c.sql ; rollback: scripts/qa/inbox-cpu/rollback-1c.sql
-- Those files are verbatim QA artifacts: they do not set lock_timeout, which a real apply and rollback must do (see the report, section 7).
