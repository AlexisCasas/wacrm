#!/usr/bin/env bash
# RELEASE-FOUR-01 schema compatibility on a DISPOSABLE loopback Supabase (never production).
# cwd = the PRODUCTION-code worktree (a3aab7a1) whose supabase is running with the PRODUCTION migrations only; HEAD_DIR = this checkout.
# Applies the five post-release migrations in order under production session limits, re-applies them (idempotency), and proves the change is
# additive: no existing table/column/function signature or grant disappears or changes (only additions, replaced bodies of same-signature functions).
set -euo pipefail
: "${HEAD_DIR:?HEAD_DIR required}"
URL="$(bash "$HEAD_DIR/scripts/qa/voucher-drafts/db-url.sh")"
OUT="${COMPAT_OUT:-${RUNNER_TEMP:-.}/compat-out}"; mkdir -p "$OUT"
MIGS=(20261226000000_quick_reply_payment_marker 20261226000001_payment_pending_owner_admin_visibility 20261227000000_shalom_voucher_direct_ready 20261228000000_manual_receipt_supervisor_resolution 20261229000000_order_admin_closure)
prod_psql() { PGOPTIONS='-c lock_timeout=3s -c statement_timeout=60s' psql "$URL" -X -q -v ON_ERROR_STOP=1 "$@"; }
ms() { echo $(( ( $(date +%s%N) - $1 ) / 1000000 )); }
snap() {
  psql "$URL" -X -At -v ON_ERROR_STOP=1 -c "
    SELECT 'fn '||p.proname||'('||pg_get_function_identity_arguments(p.oid)||') -> '||pg_get_function_result(p.oid)||' secdef='||p.prosecdef||' acl='||coalesce(p.proacl::text,'')||' cfg='||coalesce(p.proconfig::text,'')
      FROM pg_proc p WHERE p.pronamespace='public'::regnamespace ORDER BY 1;
    SELECT 'col '||table_name||'.'||column_name||' '||data_type||' '||is_nullable||' '||coalesce(column_default,'')
      FROM information_schema.columns WHERE table_schema='public' ORDER BY 1;
    SELECT 'con '||conrelid::regclass||' '||conname||' '||pg_get_constraintdef(oid) FROM pg_constraint WHERE connamespace='public'::regnamespace ORDER BY 1;
    SELECT 'idx '||indexname||' '||indexdef FROM pg_indexes WHERE schemaname='public' ORDER BY 1;
    SELECT 'trg '||tgrelid::regclass||' '||tgname FROM pg_trigger WHERE NOT tgisinternal AND tgrelid::regclass::text LIKE 'public.%' ORDER BY 1;
    SELECT 'pol '||tablename||' '||policyname||' '||cmd FROM pg_policies WHERE schemaname='public' ORDER BY 1;" > "$1"
}
fnsnap() {
  psql "$URL" -X -At -v ON_ERROR_STOP=1 -c "
    SELECT 'fn '||p.proname||'('||pg_get_function_identity_arguments(p.oid)||') md5='||md5(p.prosrc)||' secdef='||p.prosecdef||' acl='||coalesce(p.proacl::text,'')||' cfg='||coalesce(p.proconfig::text,'')||' owner='||pg_get_userbyid(p.proowner)
      FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.proname IN ('order_logistics_guard','finish_order_customer_template','resolve_order_customer_template','resolve_manual_carrier_receipt_send','flag_stale_manual_receipt_for_review','cancel_abandoned_manual_receipt_claim','order_ui_states','confirmed_orders_by_ui_status','inbox_conversation_order_states') ORDER BY 1;
    SELECT 'con '||conname||' '||pg_get_constraintdef(oid) FROM pg_constraint WHERE conname IN ('order_logistics_status_shape','conversation_routing_events_reason_check') ORDER BY 1;" > "$1"
}
RB="$HEAD_DIR/docs/release-four/release-four-rollback.sql"
apply_all() { for m in "${MIGS[@]}"; do t=$(date +%s%N); prod_psql -f "$HEAD_DIR/supabase/migrations/$m.sql"; echo "applied $m in $(ms "$t") ms"; done; }
case "${1:?step}" in
  baseline) snap "$OUT/snap-base.txt"; fnsnap "$OUT/fn-base.txt"; wc -l "$OUT/snap-base.txt" "$OUT/fn-base.txt"
    for m in "${MIGS[@]}"; do v="${m%%_*}"; psql "$URL" -X -At -c "SELECT count(*) FROM supabase_migrations.schema_migrations WHERE version='$v'" | grep -qx 0 || { echo "$v already applied to the baseline" >&2; exit 1; }; done ;;
  migrate) apply_all; snap "$OUT/snap-new.txt"
    # (1) nothing that existed may be removed or changed: every baseline line must still be present
    comm -23 <(sort "$OUT/snap-base.txt") <(sort "$OUT/snap-new.txt") > "$OUT/removed-or-changed.txt" || true
    echo "--- lines removed or changed vs production (must be only the three read models / constraint widened on purpose):"; cat "$OUT/removed-or-changed.txt"
    # replaced same-signature functions keep signature/result/grants. The ONLY tolerated changes are two CHECK constraints widened on purpose by the approved PRs:
    #   conversation_routing_events_reason_check (#282: + 'order_admin_closed') and order_logistics_status_shape (#280: packaging simplification).
    # They must be re-created (present in the new snapshot) and the old definition must be a strict subset case (checked in the new definition below).
    bad="$(grep -vE '^con (conversation_routing_events conversation_routing_events_reason_check|order_logistics order_logistics_status_shape) ' "$OUT/removed-or-changed.txt" || true)"
    [ -z "$bad" ] || { echo "NON-ADDITIVE SCHEMA CHANGE:"; echo "$bad"; exit 1; }
    for c in conversation_routing_events_reason_check order_logistics_status_shape; do
      grep -q "^con .* $c " "$OUT/snap-new.txt" || { echo "constraint $c missing after the migrations" >&2; exit 1; }
    done
    grep -q "order_admin_closed" <(grep 'conversation_routing_events_reason_check' "$OUT/snap-new.txt") || { echo "routing reason check does not allow order_admin_closed" >&2; exit 1; }
    for r in order_confirmed derived_to_commercial backfill logistics_completed order_finalized_grace_elapsed; do
      grep -q "$r" <(grep 'conversation_routing_events_reason_check' "$OUT/snap-new.txt") || { echo "routing reason $r was dropped" >&2; exit 1; }
    done
    echo '--- widened constraints (new definitions):'; grep -E '^con (conversation_routing_events conversation_routing_events_reason_check|order_logistics order_logistics_status_shape) ' "$OUT/snap-new.txt" | cut -c1-900
    echo 'additions:'; comm -13 <(sort "$OUT/snap-base.txt") <(sort "$OUT/snap-new.txt") | tee "$OUT/additions.txt" | wc -l ;;
  rerun) for i in 1 2; do apply_all; done; snap "$OUT/snap-rerun.txt"
    diff "$OUT/snap-new.txt" "$OUT/snap-rerun.txt" >&2 || { echo 'RE-EXECUTION CHANGED THE SCHEMA' >&2; exit 1; }; echo 'RE-EXECUTION IS IDEMPOTENT' ;;
  rollback-refusal) # rows the old CHECK would reject must make the recovery refuse and change nothing
    fnsnap "$OUT/fn-new.txt"
    psql "$URL" -X -q -v ON_ERROR_STOP=1 -c "SET session_replication_role = replica; INSERT INTO public.conversation_routing_events (id, account_id, conversation_id, from_stage, to_stage, reason, actor_name) VALUES ('00000000-0000-4000-8000-0000000000f4', '00000000-0000-4000-8000-0000000000a1', '00000000-0000-4000-8000-0000000000c1', 'logistics', 'commercial', 'order_admin_closed', 'qa-refusal');"
    set +e; err="$(prod_psql -f "$RB" 2>&1)"; rc=$?; set -e
    [ "$rc" != 0 ] && echo "$err" | grep -q RELEASE4_ROLLBACK_REFUSED || { echo "recovery did not refuse: $err" >&2; exit 1; }
    fnsnap "$OUT/fn-refused.txt"; diff "$OUT/fn-new.txt" "$OUT/fn-refused.txt" >&2 || { echo 'RECOVERY CHANGED SOMETHING WHILE REFUSING' >&2; exit 1; }
    echo 'RECOVERY REFUSED, NOTHING CHANGED'
    psql "$URL" -X -q -v ON_ERROR_STOP=1 -c "SET session_replication_role = replica; DELETE FROM public.conversation_routing_events WHERE id='00000000-0000-4000-8000-0000000000f4';" ;;
  rollback) # restores the production definition of every replaced function and the two CHECKs; re-executable
    for i in 1 2; do t=$(date +%s%N); prod_psql -f "$RB"; echo "recovery run #$i in $(ms "$t") ms"; done
    fnsnap "$OUT/fn-after-rollback.txt"
    diff "$OUT/fn-base.txt" "$OUT/fn-after-rollback.txt" >&2 || { echo 'RECOVERY DID NOT RESTORE THE PRODUCTION DEFINITIONS' >&2; exit 1; }
    echo 'RECOVERY RESTORED THE 9 FUNCTIONS (body md5, grants, owner, config) AND THE 2 CHECKS EXACTLY; ADDITIVE OBJECTS KEPT'
    psql "$URL" -X -At -c "SELECT 'kept: '||count(*) FROM information_schema.tables WHERE table_schema='public' AND table_name IN ('order_admin_closures','order_manual_carrier_receipt_resolution_events')" ;;
  *) echo "unknown step" >&2; exit 2 ;;
esac
