-- PROBE ONLY (branch qa/f3-ddl-probe-20261204). Never to be merged. Tests which DDL the Supabase CLI executor accepts.
CREATE TABLE IF NOT EXISTS public.zz_probe (id int PRIMARY KEY, kind text);
CREATE INDEX CONCURRENTLY IF NOT EXISTS zz_probe_kind_idx ON public.zz_probe (kind) WHERE kind = 'x';
