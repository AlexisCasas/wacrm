-- F3-04B design candidate ONLY. NOT A MIGRATION. Use in disposable QA with ROLLBACK.
-- No live API, stock adjustment, reservation worker, money movement or resale.
-- Business gates D03/D04/D05/D13/D14/D15 remain unapproved.
-- A candidate is never automatically a physically recovered or available unit.
CREATE UNIQUE INDEX f304b_candidate_account_draft
  ON public.recovery_candidates(id,account_id,order_id);
CREATE TABLE public.recovered_physical_units (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL REFERENCES public.accounts(id),
  original_candidate_id UUID NOT NULL,
  original_order_id UUID NOT NULL,
  external_unit_key TEXT NOT NULL,
  physically_verified_quantity INTEGER NOT NULL,
  custody_status TEXT NOT NULL DEFAULT 'unverified',
  receipt_reference UUID,
  inspection_note TEXT,
  observed_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT f304b_unit_candidate FOREIGN KEY(original_candidate_id,account_id,original_order_id)
    REFERENCES public.recovery_candidates(id,account_id,order_id),
  CONSTRAINT f304b_unit_order FOREIGN KEY(original_order_id,account_id)
    REFERENCES public.order_confirmations(id,account_id),
  CONSTRAINT f304b_unit_key CHECK (char_length(btrim(external_unit_key)) BETWEEN 8 AND 100),
  CONSTRAINT f304b_unit_qty CHECK (physically_verified_quantity > 0),
  CONSTRAINT f304b_unit_custody CHECK (custody_status IN ('unverified','in_return','at_agency','at_warehouse','quarantined')),
  CONSTRAINT f304b_unit_receipt CHECK(custody_status NOT IN ('at_agency','at_warehouse') OR receipt_reference IS NOT NULL),
  CONSTRAINT f304b_unit_identity UNIQUE(account_id,original_order_id,external_unit_key),
  CONSTRAINT f304b_unit_account_id UNIQUE(id,account_id)
);
-- Reservation state is a proposed future data model. There is no route or
-- privilege that can change a reservation. A pending policy MUST NOT
-- be assumed to enable inserting a held row.
CREATE TABLE public.recovery_reservations (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id UUID NOT NULL,
  physical_unit_id UUID NOT NULL,
  operation_key TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'proposed',
  requested_by UUID NOT NULL,
  requested_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  expires_at TIMESTAMPTZ,
  released_at TIMESTAMPTZ,
  reason TEXT NOT NULL,
  CONSTRAINT f304b_reservation_unit FOREIGN KEY(physical_unit_id,account_id)
    REFERENCES public.recovered_physical_units(id,account_id),
  CONSTRAINT f304b_reservation_status CHECK(status IN ('proposed','held','released','expired','voided')),
  CONSTRAINT f304b_reservation_operation CHECK(operation_key ~ '^[A-Za-z0-9_-]{8,100}$'),
  CONSTRAINT f304b_reservation_reason CHECK(char_length(btrim(reason)) BETWEEN 1 AND 500),
  CONSTRAINT f304b_reservation_time CHECK(
    (status IN ('proposed','held') AND released_at IS NULL)
    OR (status IN ('released','expired','voided') AND released_at IS NOT NULL)
  ),
  CONSTRAINT f304b_reservation_expiration CHECK(
    (status <> 'held') OR (expires_at IS NOT NULL AND expires_at > requested_at)
  ),
  CONSTRAINT f304b_reservation_request_once UNIQUE(account_id,operation_key)
);
-- Even before an eventual atomic write RPC exists, two simultaneous
-- claimed reservations cannot both commit for one physical unit.
CREATE UNIQUE INDEX f304b_one_held_reservation_per_unit
  ON public.recovery_reservations(account_id,physical_unit_id)
  WHERE status = 'held';
CREATE INDEX f304b_reservation_unit_history
  ON public.recovery_reservations(account_id,physical_unit_id,requested_at DESC,id DESC);

-- Draft-only transition fence. No executable service_role or browser write access.
-- The fields identifying a reservation remain immutable. This guard prevents
-- changing or deleting historical reservations, and disallows reopening them.
CREATE FUNCTION public.f304b_reservation_transition_guard()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $f304b_guard$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'reservation_history_immutable' USING ERRCODE = '42501';
  END IF;
  IF (to_jsonb(NEW) - ARRAY['status','released_at'])
     IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status','released_at']) THEN
    RAISE EXCEPTION 'reservation_identity_immutable' USING ERRCODE = '42501';
  END IF;
  IF NOT (
    (OLD.status = 'proposed' AND NEW.status IN ('held','voided'))
    OR (OLD.status = 'held' AND NEW.status IN ('released','expired'))
  ) OR
    (NEW.status IN ('released','expired','voided') AND NEW.released_at IS NULL)
    OR (NEW.status = 'held' AND NEW.released_at IS NOT NULL)
    OR (NEW.status = 'expired' AND (OLD.expires_at IS NULL OR OLD.expires_at > clock_timestamp()))
    OR (NEW.status = 'held' AND (NEW.expires_at IS NULL OR NEW.expires_at <= clock_timestamp())) THEN
    RAISE EXCEPTION 'invalid_reservation_transition' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END
$f304b_guard$;
CREATE TRIGGER f304b_reservation_transition_guard
  BEFORE UPDATE OR DELETE ON public.recovery_reservations
  FOR EACH ROW EXECUTE FUNCTION public.f304b_reservation_transition_guard();

ALTER TABLE public.recovered_physical_units ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.recovery_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.recovered_physical_units,public.recovery_reservations
  FROM PUBLIC,anon,authenticated,service_role;
-- No policies, grants or write RPC. Both tables remain inaccessible
-- until scope, source-of-truth and reservation/release actions pass QA.
