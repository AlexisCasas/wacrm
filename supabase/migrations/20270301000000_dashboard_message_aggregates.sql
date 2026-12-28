-- The dashboard downloaded raw messages and aggregated them in the browser. PostgREST returns at most 1000 rows (PGRST_DB_MAX_ROWS), so the
-- conversations series only counted the oldest 1000 messages of the range and the response time only the first 1000 by conversation.
-- Both are now aggregated here. SECURITY INVOKER: the caller's row-level security decides which messages count, as before.
BEGIN;
SET LOCAL lock_timeout = '3s';

-- One row per local day that has messages. Bot and agent are both outgoing.
CREATE OR REPLACE FUNCTION public.dashboard_message_series(p_since timestamptz, p_timezone text)
RETURNS TABLE (day date, incoming bigint, outgoing bigint)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, pg_temp AS $$
  SELECT (m.created_at AT TIME ZONE p_timezone)::date,
         count(*) FILTER (WHERE m.sender_type = 'customer'),
         count(*) FILTER (WHERE m.sender_type <> 'customer')
    FROM public.messages m
   WHERE m.created_at >= p_since
   GROUP BY 1
   ORDER BY 1
$$;

-- First response: in each conversation, the first customer message still unanswered paired with the next agent/bot message.
-- One row per local day of the customer message, with the sum and count of its samples.
CREATE OR REPLACE FUNCTION public.dashboard_response_time(p_since timestamptz, p_timezone text)
RETURNS TABLE (day date, total_minutes double precision, samples bigint)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, pg_temp AS $$
  WITH ordered AS (
    SELECT m.conversation_id, m.created_at, m.id, m.sender_type = 'customer' AS from_customer,
           lag(m.sender_type = 'customer', 1, false) OVER (PARTITION BY m.conversation_id ORDER BY m.created_at, m.id) AS previous_from_customer
      FROM public.messages m
     WHERE m.created_at >= p_since
  ), turns AS (
    -- Keeping only the changes of side leaves alternating pairs: first unanswered customer message, then its answer.
    SELECT o.from_customer, o.created_at,
           lead(o.created_at) OVER (PARTITION BY o.conversation_id ORDER BY o.created_at, o.id) AS answered_at
      FROM ordered o
     WHERE o.from_customer <> o.previous_from_customer
  )
  SELECT (t.created_at AT TIME ZONE p_timezone)::date,
         (sum(extract(epoch FROM t.answered_at - t.created_at)) / 60)::double precision,
         count(*)
    FROM turns t
   WHERE t.from_customer AND t.answered_at IS NOT NULL
   GROUP BY 1
   ORDER BY 1
$$;

REVOKE ALL ON FUNCTION public.dashboard_message_series(timestamptz, text), public.dashboard_response_time(timestamptz, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.dashboard_message_series(timestamptz, text), public.dashboard_response_time(timestamptz, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
COMMIT;
