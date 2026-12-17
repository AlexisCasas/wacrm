-- ROS-02, run by an operator AFTER the migration and the app image are in production, for ONE account, at a quiet hour:
--   psql -v account=<account uuid> -v from="'2026-11-01'" -f supabase/release/ros02-enable-and-backfill.sql
-- Each week is its own short transaction. Repeating it inserts nothing new.
\set ON_ERROR_STOP on
INSERT INTO public.chat_document_search_settings(account_id, enabled) VALUES (:'account', true)
  ON CONFLICT (account_id) DO UPDATE SET enabled = true, updated_at = now();
SELECT format('SELECT %L AS week, public.backfill_chat_documents(%L, %L, %L) AS added;', w, :'account', w, w + interval '7 days')
  FROM generate_series(:from::timestamptz, now(), interval '7 days') AS w \gexec
