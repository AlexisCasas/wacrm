begin;
set local lock_timeout = '2s';
-- Exact original expression of production (read from pg_policies).
alter policy conversations_select on public.conversations using (is_account_member(account_id) AND conversation_operational_access(account_id, id));

commit;
