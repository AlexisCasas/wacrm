-- ROLLBACK of 20261219000000_order_voucher_drafts.sql (VOUCHER-DRAFTS-01). NOT applied anywhere. Review before use; run in ONE transaction.
--
-- Order of operations for a real rollback:
--   1. Deploy the previous application image first (it never reads draft / discarded rows, so it is safe either way, but it must not call the RPCs).
--   2. Decide what happens to rows in `draft` / `discarded`:  by default they are KEPT as history by moving them to `rejected`
--      (a draft was never reviewed; `rejected` is the closest terminal state the old schema knows). Nothing is deleted.
--   3. Restore the previous constraints, guard and event vocabulary, drop the new functions.
BEGIN;

-- 2. keep the history under a state the old code understands (the guard would refuse the move, so it is disabled for this statement only)
ALTER TABLE public.order_documents DISABLE TRIGGER order_documents_guard;
UPDATE public.order_documents SET status = 'rejected' WHERE kind = 'voucher' AND status IN ('draft', 'discarded');
ALTER TABLE public.order_documents ENABLE TRIGGER order_documents_guard;

-- the new audit events keep their rows: map them to the closest old types before restoring the old CHECK (append-only table: guard disabled once)
ALTER TABLE public.order_logistics_events DISABLE TRIGGER USER;
-- the original type is kept in detail.rolled_back_from so the trail loses nothing (id, created_at, document, actor are untouched)
UPDATE public.order_logistics_events SET detail = detail || jsonb_build_object('rolled_back_from', event_type), event_type = 'voucher_uploaded' WHERE event_type = 'voucher_draft_saved';
UPDATE public.order_logistics_events SET detail = detail || jsonb_build_object('rolled_back_from', event_type), event_type = 'voucher_rejected' WHERE event_type = 'voucher_draft_discarded';
UPDATE public.order_logistics_events SET detail = detail || jsonb_build_object('rolled_back_from', event_type), event_type = 'voucher_uploaded' WHERE event_type = 'voucher_draft_submitted';
ALTER TABLE public.order_logistics_events ENABLE TRIGGER USER;

-- 3. new functions
DROP FUNCTION IF EXISTS public.submit_order_voucher_draft(UUID, UUID, UUID, INTEGER);
DROP FUNCTION IF EXISTS public.discard_order_voucher_draft(UUID, UUID, UUID, INTEGER);
DROP FUNCTION IF EXISTS public.order_voucher_draft_transition(UUID, UUID, UUID, TEXT, INTEGER);
DROP FUNCTION IF EXISTS public.save_order_voucher_draft(UUID, UUID, UUID, UUID, TEXT, TEXT, TEXT, TEXT, BIGINT, TEXT, BOOLEAN);

-- previous constraints
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_draft_shape;
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_voucher_shape;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_voucher_shape CHECK (
  kind <> 'voucher' OR (source = 'upload' AND status IN ('pending_review', 'validated', 'rejected', 'superseded'))
);
ALTER TABLE public.order_documents DROP CONSTRAINT IF EXISTS order_documents_status_check;
ALTER TABLE public.order_documents ADD CONSTRAINT order_documents_status_check CHECK (status IN ('pending_review', 'validated', 'rejected', 'superseded', 'active'));
-- event vocabulary: the CURRENT list minus the three draft events (never a hard-coded list: later migrations extended it)
DO $$
DECLARE v_def TEXT; v_types TEXT[];
BEGIN
  SELECT pg_get_constraintdef(c.oid) INTO v_def FROM pg_constraint c
   WHERE c.conname = 'order_logistics_events_type_check' AND c.conrelid = 'public.order_logistics_events'::regclass;
  SELECT array_agg(DISTINCT m[1]) INTO v_types FROM regexp_matches(v_def, '''([a-z_0-9]+)''', 'g') AS m;
  v_types := ARRAY(SELECT x FROM unnest(v_types) x WHERE x NOT IN ('voucher_draft_saved', 'voucher_draft_submitted', 'voucher_draft_discarded'));
  ALTER TABLE public.order_logistics_events DROP CONSTRAINT order_logistics_events_type_check;
  EXECUTE format('ALTER TABLE public.order_logistics_events ADD CONSTRAINT order_logistics_events_type_check CHECK (event_type IN (%s))',
                 (SELECT string_agg(quote_literal(x), ', ' ORDER BY x) FROM unnest(v_types) x));
END $$;

-- guard: order_documents_guard() is intentionally LEFT as migrated. Its draft/discarded branches are dead code once the CHECK above forbids those
-- states, so there is no second copy of the old body to drift. (Verified by scripts/qa/voucher-drafts/verify-rollback.sh.)
COMMIT;
