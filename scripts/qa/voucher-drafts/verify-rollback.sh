#!/usr/bin/env bash
# Proves docs/orders/voucher-drafts/ROLLBACK.sql on a DISPOSABLE local database with synthetic data only (the same fixtures as the behaviour test).
# The behaviour test is replayed without its final ROLLBACK, the rollback script is run, then the audit trail and schema are asserted.
# The database is left rolled back, so run this LAST. Never point it at a real database (db-url.sh refuses anything but loopback).
set -euo pipefail
cd "$(dirname "$0")/../../.."
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
head -n -1 supabase/ci/order-voucher-drafts-test.sql > "$T/run.sql"   # drop the final ROLLBACK;
cat >> "$T/run.sql" <<'SQL'
CREATE TEMP TABLE rb_ev AS SELECT id, event_type, created_at, document_id, order_id, actor_user_id FROM public.order_logistics_events;
CREATE TEMP TABLE rb_doc AS SELECT id, status, storage_path FROM public.order_documents;
CREATE TEMP TABLE rb_types AS SELECT DISTINCT m[1] AS t FROM regexp_matches((SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname='order_logistics_events_type_check'), '''([a-z_0-9]+)''', 'g') m;
CREATE TEMP TABLE rb_stat AS SELECT
  (SELECT count(*) FROM rb_ev WHERE event_type LIKE 'voucher_draft_%') AS n_draft_ev,
  (SELECT count(*) FROM rb_doc WHERE status IN ('draft','discarded')) AS n_draft_doc,
  (SELECT count(*) FROM rb_doc WHERE status = 'validated') AS n_validated;
DO $$ BEGIN
  IF (SELECT n_draft_ev FROM rb_stat) < 4 OR (SELECT n_draft_doc FROM rb_stat) < 3 OR (SELECT n_validated FROM rb_stat) < 1 THEN
    RAISE EXCEPTION 'rollback test precondition: fixtures are too thin (draft events %, draft/discarded docs %, validated %)', (SELECT n_draft_ev FROM rb_stat), (SELECT n_draft_doc FROM rb_stat), (SELECT n_validated FROM rb_stat); END IF;
END $$;
\echo ---- running ROLLBACK.sql
\i docs/orders/voucher-drafts/ROLLBACK.sql
DO $$
DECLARE r text; v_def text;
BEGIN
  -- audit trail: same rows, same identity, same time, same actor; nothing deleted
  IF (SELECT count(*) FROM public.order_logistics_events) <> (SELECT count(*) FROM rb_ev) THEN RAISE EXCEPTION 'FAIL events count changed'; END IF;
  IF EXISTS (SELECT 1 FROM rb_ev b LEFT JOIN public.order_logistics_events e USING (id) WHERE e.id IS NULL OR e.created_at IS DISTINCT FROM b.created_at
             OR e.document_id IS DISTINCT FROM b.document_id OR e.order_id IS DISTINCT FROM b.order_id OR e.actor_user_id IS DISTINCT FROM b.actor_user_id) THEN
    RAISE EXCEPTION 'FAIL event identity/time/document/actor changed'; END IF;
  RAISE NOTICE 'PASS audit trail: % events, ids, timestamps, documents and actors intact', (SELECT count(*) FROM rb_ev);
  -- only the draft event types were touched, and the original type is recoverable
  IF EXISTS (SELECT 1 FROM rb_ev b JOIN public.order_logistics_events e USING (id) WHERE b.event_type NOT LIKE 'voucher_draft_%' AND e.event_type <> b.event_type) THEN RAISE EXCEPTION 'FAIL a non-draft event was altered'; END IF;
  IF EXISTS (SELECT 1 FROM rb_ev b JOIN public.order_logistics_events e USING (id) WHERE b.event_type LIKE 'voucher_draft_%' AND e.detail->>'rolled_back_from' IS DISTINCT FROM b.event_type) THEN RAISE EXCEPTION 'FAIL original draft event type not preserved'; END IF;
  IF EXISTS (SELECT 1 FROM public.order_logistics_events WHERE event_type LIKE 'voucher_draft_%') THEN RAISE EXCEPTION 'FAIL draft event types remain'; END IF;
  RAISE NOTICE 'PASS draft events remapped; original type kept in detail.rolled_back_from';
  -- documents: nothing deleted, file paths kept, drafts/discarded kept as rejected, everything else untouched
  IF (SELECT count(*) FROM public.order_documents) <> (SELECT count(*) FROM rb_doc) THEN RAISE EXCEPTION 'FAIL documents count changed'; END IF;
  IF EXISTS (SELECT 1 FROM rb_doc b JOIN public.order_documents d USING (id) WHERE d.storage_path IS DISTINCT FROM b.storage_path
             OR (b.status IN ('draft','discarded') AND d.status <> 'rejected') OR (b.status NOT IN ('draft','discarded') AND d.status <> b.status)) THEN RAISE EXCEPTION 'FAIL document status/path'; END IF;
  RAISE NOTICE 'PASS documents: none deleted, paths kept, draft/discarded -> rejected, others unchanged';
  -- schema restored
  SELECT pg_get_constraintdef(oid) INTO v_def FROM pg_constraint WHERE conname = 'order_documents_status_check';
  IF v_def LIKE '%draft%' OR v_def LIKE '%discarded%' THEN RAISE EXCEPTION 'FAIL status CHECK still allows draft/discarded'; END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE proname IN ('save_order_voucher_draft','submit_order_voucher_draft','discard_order_voucher_draft','order_voucher_draft_transition')) THEN RAISE EXCEPTION 'FAIL draft functions remain'; END IF;
  IF EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'order_documents_draft_shape') THEN RAISE EXCEPTION 'FAIL draft_shape remains'; END IF;
  IF (SELECT array_agg(t ORDER BY t) FROM rb_types WHERE t NOT LIKE 'voucher_draft_%') IS DISTINCT FROM
     (SELECT array_agg(m[1] ORDER BY m[1]) FROM (SELECT DISTINCT m FROM regexp_matches((SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname='order_logistics_events_type_check'), '''([a-z_0-9]+)''', 'g') m) q(m))
  THEN RAISE EXCEPTION 'FAIL event vocabulary is not the previous one'; END IF;
  RAISE NOTICE 'PASS schema: CHECKs restored, functions dropped, event vocabulary = previous (later migrations preserved)';
  -- protections are back on: append-only events and the document guard
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid IN ('public.order_logistics_events'::regclass, 'public.order_documents'::regclass) AND NOT tgisinternal AND tgenabled <> 'O') THEN
    RAISE EXCEPTION 'FAIL a user trigger stayed disabled'; END IF;
  BEGIN UPDATE public.order_logistics_events SET outcome = outcome WHERE id = (SELECT id FROM rb_ev LIMIT 1); RAISE EXCEPTION 'FAIL events are no longer append-only';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN UPDATE public.order_documents SET status = 'draft' WHERE id = (SELECT id FROM rb_doc LIMIT 1); RAISE EXCEPTION 'FAIL draft status accepted after rollback';
  EXCEPTION WHEN check_violation OR insufficient_privilege OR raise_exception THEN GET STACKED DIAGNOSTICS r = MESSAGE_TEXT; IF r LIKE 'FAIL%' THEN RAISE; END IF; END;
  RAISE NOTICE 'PASS triggers re-enabled: append-only audit and document guard enforced; draft status rejected';
END $$;
ROLLBACK;
SQL
psql "$(bash scripts/qa/voucher-drafts/db-url.sh)" -X -v ON_ERROR_STOP=1 -f "$T/run.sql" 2>&1 | tee /tmp/voucher-drafts-rollback.log
test "$(grep -c 'NOTICE:  PASS' /tmp/voucher-drafts-rollback.log)" -ge 5 || { echo 'rollback verification incomplete'; exit 1; }
