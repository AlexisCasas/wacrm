-- WACRM-PERF-03: the dashboard filters and orders these tables by date. Run OUTSIDE a transaction (CONCURRENTLY).
-- A failed concurrent build leaves an INVALID index that IF NOT EXISTS would skip: check pg_index.indisvalid after applying.
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_messages_created_at ON public.messages (created_at);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_automation_logs_created_at ON public.automation_logs (created_at DESC);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_contacts_created_at ON public.contacts (created_at DESC);
