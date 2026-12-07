-- F3-03B: draft, NOT a migration. Use only in disposable QA with ROLLBACK.
-- Recording human review observations is NOT cancellation approval or refund.
-- Existing orders, money, stock, shipments, and incidents are untouched.
CREATE UNIQUE INDEX late_cancellation_requests_id_account_review_draft
  ON public.late_cancellation_requests(id, account_id);

CREATE TABLE public.late_cancellation_review_notes (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  request_id UUID NOT NULL,
  actor_user_id UUID NOT NULL,
  actor_area TEXT NOT NULL,
  note_kind TEXT NOT NULL,
  note TEXT NOT NULL,
  request_key TEXT NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT lc_review_note_account FOREIGN KEY(account_id)
    REFERENCES public.accounts(id),
  CONSTRAINT lc_review_note_request FOREIGN KEY(request_id,account_id)
    REFERENCES public.late_cancellation_requests(id,account_id),
  CONSTRAINT lc_review_note_actor_area CHECK(actor_area IN ('logistics','supervisor')),
  CONSTRAINT lc_review_note_kind CHECK(note_kind IN ('observation','financial_followup','physical_followup','needs_clarification')),
  CONSTRAINT lc_review_note_length CHECK(char_length(btrim(note)) BETWEEN 1 AND 500),
  CONSTRAINT lc_review_note_key_length CHECK(request_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  CONSTRAINT lc_review_note_idempotent UNIQUE(account_id,request_id,request_key)
);
CREATE INDEX late_cancellation_review_notes_history_draft
  ON public.late_cancellation_review_notes(account_id,request_id,created_at DESC,id DESC);

ALTER TABLE public.late_cancellation_review_notes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.late_cancellation_review_notes FROM PUBLIC,anon,authenticated,service_role;
-- Deny-by-default. No browser grant, read policy, or application endpoint.
-- These may only be added after the staged SQL and business gates are certified.
-- Dedicated trigger: order_shipments_append_only_guard() expects an
-- order_id column which notes do not have. Never reuse shipment-specific
-- historical guards on other tables.
CREATE FUNCTION public.lc_review_note_immutable_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path=public AS $lc_review_note_guard$
BEGIN
  RAISE EXCEPTION 'late_cancellation_review_note_immutable' USING ERRCODE='42501';
END;
$lc_review_note_guard$;
REVOKE ALL ON FUNCTION public.lc_review_note_immutable_guard()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER lc_review_note_immutable
  BEFORE UPDATE OR DELETE ON public.late_cancellation_review_notes
  FOR EACH ROW EXECUTE FUNCTION public.lc_review_note_immutable_guard();

-- Read-only historical note summary, not a cancellation decision.
-- Caller RLS is preserved, and no application role receives SELECT.
CREATE VIEW public.late_cancellation_review_note_summary
WITH (security_invoker=true) AS
SELECT r.account_id, r.id AS request_id,
       COUNT(n.id)::integer AS observation_count,
       MAX(n.created_at) AS last_observation_at
FROM public.late_cancellation_requests r
LEFT JOIN public.late_cancellation_review_notes n
  ON n.account_id=r.account_id AND n.request_id=r.id
GROUP BY r.account_id,r.id;
REVOKE ALL ON public.late_cancellation_review_note_summary
 FROM PUBLIC,anon,authenticated,service_role;
