-- Run OUTSIDE a transaction.
DROP INDEX CONCURRENTLY IF EXISTS public.idx_messages_created_at;
DROP INDEX CONCURRENTLY IF EXISTS public.idx_automation_logs_created_at;
DROP INDEX CONCURRENTLY IF EXISTS public.idx_contacts_created_at;
