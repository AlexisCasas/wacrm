-- F3-NR-04 · Read-only, account-scoped keyset window for Logistics.
-- Depends on F3-02A. Does not modify shipments, customer messages, payments,
-- assignments, tracking or any pre-existing Shalom function.
-- The business D+20/D+30 labels are separate from the existing D+16
-- detector and pre-existing Shalom "abandonment" semantics.
-- STAGED ONLY: not in supabase/migrations, not applied to any database.
-- Match management only to the same Shalom guide/destination episode.
-- Solved episodes remain in history; never suppress a new episode.
-- Move to registered migrations only after a reviewed migration inventory,
-- clean-DB integration checks and an explicit release gate.
CREATE OR REPLACE FUNCTION public.list_non_pickup_age_candidates(
  p_account UUID,
  p_filter TEXT DEFAULT 'active',
  p_after UUID DEFAULT NULL,
  p_limit INTEGER DEFAULT 25
)
RETURNS TABLE (
  order_id UUID,
  arrival_date DATE,
  date_basis TEXT,
  outcome TEXT,
  age_bucket TEXT,
  days_since_arrival INTEGER,
  management_status TEXT,
  case_id UUID,
  row_version INTEGER
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH context AS (
    SELECT (now() AT TIME ZONE 'America/Lima')::date AS today_lima
  ), evaluations AS MATERIALIZED (
    SELECT e.order_id, e.arrival_date, e.date_basis, e.outcome, c.management_status, c.id AS case_id, c.row_version
    FROM public.shalom_no_pickup_evaluate(p_account, 16, now()) e
    LEFT JOIN public.non_pickup_cases c
      ON c.account_id = p_account AND c.order_id = e.order_id
     AND c.identifier_version = e.identifier_version
     AND c.destination_episode = e.destination_episode
     AND c.arrival_date = e.arrival_date
    WHERE p_account IS NOT NULL
      AND EXISTS (
        SELECT 1
        FROM public.order_integration_settings s
        WHERE s.account_id = p_account AND s.logistics_mvp_enabled IS TRUE
      )
      AND EXISTS (
        SELECT 1
        FROM public.order_shipment_settings s
        WHERE s.account_id = p_account AND s.shalom_tracking_enabled IS TRUE
      )
  ), projected AS (
    SELECT e.order_id, e.arrival_date, e.date_basis, e.outcome, e.management_status, e.case_id, e.row_version,
      CASE
        WHEN e.outcome IN ('eligible', 'not_due')
          AND e.date_basis IN ('calendar_date', 'zoned_timestamp')
          AND e.arrival_date IS NOT NULL AND e.arrival_date <= c.today_lima
        THEN CASE
          WHEN (c.today_lima - e.arrival_date) >= 30 THEN 'abandonment_review'
          WHEN (c.today_lima - e.arrival_date) >= 20 THEN 'review_offer'
          ELSE 'not_due'
        END
        WHEN e.outcome IN ('picked_up', 'cancelled', 'closed', 'not_at_destination') THEN 'not_applicable'
        ELSE 'requires_review'
      END AS age_bucket,
      CASE
        WHEN e.outcome IN ('eligible', 'not_due')
          AND e.date_basis IN ('calendar_date', 'zoned_timestamp')
          AND e.arrival_date IS NOT NULL AND e.arrival_date <= c.today_lima
        THEN c.today_lima - e.arrival_date
        ELSE NULL::INTEGER
      END AS days_since_arrival
    FROM evaluations e CROSS JOIN context c
  )
  SELECT q.order_id, q.arrival_date, q.date_basis, q.outcome,
         q.age_bucket, q.days_since_arrival, q.management_status, q.case_id, q.row_version
  FROM projected q
  WHERE p_filter IN ('active', 'review_offer', 'abandonment_review', 'requires_review', 'resolved')
    AND p_limit BETWEEN 1 AND 50
    AND (p_after IS NULL OR q.order_id < p_after)
    AND (
      (p_filter = 'active' AND q.management_status IS DISTINCT FROM 'resolved' AND q.age_bucket IN ('review_offer', 'abandonment_review'))
      OR (p_filter = 'review_offer' AND q.management_status IS DISTINCT FROM 'resolved' AND q.age_bucket = 'review_offer')
      OR (p_filter = 'abandonment_review' AND q.management_status IS DISTINCT FROM 'resolved' AND q.age_bucket = 'abandonment_review')
      OR (p_filter = 'requires_review' AND q.management_status IS DISTINCT FROM 'resolved' AND q.age_bucket = 'requires_review')
      OR (p_filter = 'resolved' AND q.management_status = 'resolved')
    )
  ORDER BY q.order_id DESC
  LIMIT LEAST(GREATEST(p_limit, 1), 50) + 1
$$;
ALTER FUNCTION public.list_non_pickup_age_candidates(UUID, TEXT, UUID, INTEGER) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.list_non_pickup_age_candidates(UUID, TEXT, UUID, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_non_pickup_age_candidates(UUID, TEXT, UUID, INTEGER) TO service_role;
