-- F3-04C: DRAFT structural link ONLY; not a migration or sale operation.
-- D03/D04/D05/D11/D12/D13/D14/D15 business decisions remain pending.
-- This model DOES NOT create orders, take payments, move stock, refund, or activate resale.
-- Must be used with F3-04B draft in a disposable PostgreSQL transaction with ROLLBACK.
CREATE UNIQUE INDEX f304c_unit_order_key_draft
  ON public.recovered_physical_units(id,account_id,original_order_id);
CREATE UNIQUE INDEX f304c_reservation_unit_key_draft
  ON public.recovery_reservations(id,account_id,physical_unit_id);
CREATE TABLE public.recovery_resale_links (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  original_order_id UUID NOT NULL,
  new_order_id UUID NOT NULL,
  physical_unit_id UUID NOT NULL,
  reservation_id UUID NOT NULL,
  record_key TEXT NOT NULL,
  recorded_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  -- 'draft_link' is merely an audit candidate, never approval to fulfil a sale.
  linkage_status TEXT NOT NULL DEFAULT 'draft_link',
  CONSTRAINT f304c_two_different_orders CHECK(original_order_id <> new_order_id),
  CONSTRAINT f304c_status CHECK(linkage_status = 'draft_link'),
  CONSTRAINT f304c_record_key CHECK(record_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  CONSTRAINT f304c_original_order FOREIGN KEY(original_order_id,account_id)
    REFERENCES public.order_confirmations(id,account_id),
  CONSTRAINT f304c_new_order FOREIGN KEY(new_order_id,account_id)
    REFERENCES public.order_confirmations(id,account_id),
  CONSTRAINT f304c_unit_original_order FOREIGN KEY(physical_unit_id,account_id,original_order_id)
    REFERENCES public.recovered_physical_units(id,account_id,original_order_id),
  CONSTRAINT f304c_reservation_same_unit FOREIGN KEY(reservation_id,account_id,physical_unit_id)
    REFERENCES public.recovery_reservations(id,account_id,physical_unit_id),
  CONSTRAINT f304c_one_new_order UNIQUE(account_id,new_order_id),
  CONSTRAINT f304c_one_reservation_link UNIQUE(account_id,reservation_id),
  -- One physical unit can appear in at most one resale lineage, even if
  -- the old reservation is subsequently released and a fresh one created.
  CONSTRAINT f304c_one_physical_unit_link UNIQUE(account_id,physical_unit_id),
  CONSTRAINT f304c_idempotent UNIQUE(account_id,record_key)
);
CREATE INDEX f304c_origin_history ON public.recovery_resale_links
  (account_id,original_order_id,recorded_at DESC,id DESC);
-- Draft-link preflight is not a commercial authorisation. It only refuses
-- stale/non-held reservations and unverified physical custody, and locks the
-- evidence rows against competing release/status changes during insertion.
-- Business approvals and live-state revalidation are still REQUIRED in any
-- future write RPC; there are NO app privileges to insert links.
CREATE FUNCTION public.f304c_resale_link_preflight() RETURNS trigger
LANGUAGE plpgsql SET search_path=public AS $f304c_preflight$
DECLARE
  v_status TEXT;
  v_expires TIMESTAMPTZ;
  v_custody TEXT;
  v_receipt UUID;
  v_candidate_status TEXT;
BEGIN
  SELECT r.status,r.expires_at,u.custody_status,u.receipt_reference,c.status
    INTO v_status,v_expires,v_custody,v_receipt,v_candidate_status
  FROM public.recovery_reservations r
    JOIN public.recovered_physical_units u
      ON u.id=r.physical_unit_id AND u.account_id=r.account_id
    JOIN public.recovery_candidates c
      ON c.id=u.original_candidate_id AND c.account_id=u.account_id
  WHERE r.id=NEW.reservation_id
    AND r.account_id=NEW.account_id
    AND r.physical_unit_id=NEW.physical_unit_id
    AND u.original_order_id=NEW.original_order_id
  FOR UPDATE OF r,u,c;
  -- A missing/mismatched relation is rejected by the declarative
  -- account-scoped foreign keys (23503), keeping that diagnostic precise.
  -- The guard handles only EXISTING matching records whose state is stale.
  IF NOT FOUND THEN RETURN NEW; END IF;
  IF v_status <> 'held' OR v_expires IS NULL
    OR v_expires <= clock_timestamp()
    OR v_custody <> 'at_warehouse' OR v_receipt IS NULL
    OR v_candidate_status <> 'identified' THEN
    RAISE EXCEPTION 'resale_link_evidence_not_eligible' USING ERRCODE='42501';
  END IF;
  RETURN NEW;
END;
$f304c_preflight$;
REVOKE ALL ON FUNCTION public.f304c_resale_link_preflight() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER f304c_resale_link_preflight
  BEFORE INSERT ON public.recovery_resale_links
  FOR EACH ROW EXECUTE FUNCTION public.f304c_resale_link_preflight();

-- No amendments or silent relinks. Draft remains read/write inaccessible to app roles.
CREATE FUNCTION public.f304c_resale_link_immutable() RETURNS trigger
LANGUAGE plpgsql SET search_path=public AS $f304c_immutable$
BEGIN
  RAISE EXCEPTION 'resale_link_immutable' USING ERRCODE='42501';
END;
$f304c_immutable$;
CREATE TRIGGER f304c_resale_link_immutable
  BEFORE UPDATE OR DELETE ON public.recovery_resale_links
  FOR EACH ROW EXECUTE FUNCTION public.f304c_resale_link_immutable();
ALTER TABLE public.recovery_resale_links ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.recovery_resale_links FROM PUBLIC,anon,authenticated,service_role;
-- Read-only draft reconciliation signal. Historical links stay immutable;
-- subsequent release/expiry/custody changes are surfaced for review, not
-- automatically reversed or charged. No monetary information is inferred.
-- SECURITY INVOKER (PG15+) preserves underlying RLS for future gated roles.
CREATE VIEW public.f304c_resale_link_reconciliation
WITH (security_invoker=true) AS
SELECT l.account_id,l.id AS link_id,l.original_order_id,l.new_order_id,
       l.physical_unit_id,l.reservation_id,l.recorded_at,
       CASE
         WHEN r.status <> 'held' THEN 'reservation_not_held'
         WHEN r.expires_at IS NULL OR r.expires_at <= clock_timestamp() THEN 'reservation_expired'
         WHEN u.custody_status <> 'at_warehouse' OR u.receipt_reference IS NULL THEN 'custody_unverified'
         WHEN c.status <> 'identified' THEN 'candidate_closed'
         ELSE 'pending_business_reconciliation'
       END AS review_reason
FROM public.recovery_resale_links l
JOIN public.recovery_reservations r
  ON r.id=l.reservation_id AND r.account_id=l.account_id
JOIN public.recovered_physical_units u
  ON u.id=l.physical_unit_id AND u.account_id=l.account_id
JOIN public.recovery_candidates c
  ON c.id=u.original_candidate_id AND c.account_id=u.account_id;
REVOKE ALL ON public.f304c_resale_link_reconciliation FROM PUBLIC,anon,authenticated,service_role;
-- No view grants: review-only design is invisible to app accounts until approved.
-- No policies, GRANTs, write RPCs or API. Production remains unchanged.
