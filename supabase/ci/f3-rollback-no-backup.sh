#!/usr/bin/env bash
# Phase 3 safety WITHOUT backups, on a disposable database with synthetic rows (no dump, snapshot or copy of any database is made):
#   preflight passes -> migrations change no existing row -> a failing migration leaves nothing behind ->
#   f3-rollback.sql returns every pre-existing object to its definition, deletes nothing, and can run twice.
set -euo pipefail
cd "$(dirname "$0")/../.."
image="${QA_PG_IMAGE:-supabase/postgres:17.6.1.136}"
prod="$(tr -d '[:space:]' <supabase/release/f3-production-line.txt)"
work="$(mktemp -d)"; db="f3rollback-$$"
cleanup() { docker rm -f "$db" >/dev/null 2>&1 || true; git worktree remove --force "$work/prod" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
psql_() { docker exec -i -e PGOPTIONS="-c client_min_messages=warning" "$db" psql -U supabase_admin -h /var/run/postgresql -d postgres -X -q -v ON_ERROR_STOP=1 "$@"; }
docker run -d --name "$db" --network none -e POSTGRES_PASSWORD=qa "$image" >/dev/null
for _ in $(seq 1 120); do sleep 1; log="$(docker logs "$db" 2>&1 || true)"
  if grep -q 'PostgreSQL init process complete' <<<"$log" && [[ "$(grep -c 'ready to accept connections' <<<"$log")" -ge 2 ]] && psql_ -Atc 'select 1' >/dev/null 2>&1; then break; fi; done
git worktree add --detach "$work/prod" "$prod" >/dev/null
psql_ <"$work/prod/qa/flows-safe-save/bootstrap.sql" >/dev/null
for f in "$work"/prod/supabase/migrations/*.sql; do psql_ <"$f" >/dev/null 2>"$work/err" || { echo "failed: $f"; tail -5 "$work/err"; exit 1; }; done
psql_ <"$work/prod/qa/flows-safe-save/fixtures.sql" >/dev/null
psql_ <supabase/ci/f3-rollback-seed.sql >/dev/null

# remember what existed, and its rows
psql_ >/dev/null <<'SQL'
CREATE SCHEMA f3_before;
CREATE TABLE f3_before.objects AS
  SELECT 'table' AS kind, c.oid::regclass::text AS name FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname IN ('public', 'auth', 'storage') AND c.relkind = 'r'
  UNION ALL
  SELECT 'function', p.oid::regprocedure::text FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'public' AND p.prokind IN ('f', 'p');
SQL
# FIN-08 adds four defaulted columns (order_payments x3, order_financials x1): the existing VALUES are compared, not the new columns.
rows() { psql_ -At <<'SQL'
SELECT format('%s %s', name, (xpath('/row/h/text()', query_to_xml(format('SELECT md5(coalesce(string_agg(x, %L ORDER BY x), %L)) AS h FROM (SELECT (to_jsonb(t) - ARRAY[''paid_at_precision'', ''historical_closure_at'', ''reconciliation_run_id'', ''financial_origin''])::text AS x FROM %s t) s', '|', '', name), FALSE, TRUE, '')))[1]::text)
  FROM f3_before.objects WHERE kind = 'table' ORDER BY 1;
SQL
}
fingerprint() { psql_ <supabase/ci/f3-rollback-fingerprint.sql; }
rows >"$work/rows.before"; fingerprint >"$work/objects.before"

psql_ -At <supabase/release/f3-preflight.sql | grep -q 'F3_PREFLIGHT=PASS' || { echo "preflight did not pass"; exit 1; }

# SHALOM-LOAD-01 (20270129000000) is not Phase 3 either: one trigger and one claim function, tested in closed-order-stops-tracking-test.sql.
# FIN-08 (20270128000000) is not Phase 3: it alters four existing payment functions and adds columns, has its own test (fin08-historical-paid-at-test.sql) and is rolled back by voiding its payments, not by f3-rollback.sql.
# FIN-FIX-02 is a separate administrative-closure migration, tested in its dedicated local QA; F3 rollback does not own its functions.
# RELEASE-06 reconciles six objects/migrations already installed outside the F3 rollout.
# BSUID-SEND-01 (20270203000000) has a separate, opt-in per-number switch and is NOT a Phase 3 migration.
# Its emergency rollback disables agents_manual_templates_enabled, not F3 rollback; verified by the BSUID-specific gate.
# They are covered by live-sql-parity.yml (fresh rebuild, repeat parity, recipient rollback)
# and historical/BSUID regression suites; F3 rollback must not revert them.
# ROS-09A (20270204000000) is not Phase 3: additive queue, off without a settings row, tested in flow-deferred-destination-test.sql with its own rollback script.
# FIN-FIX-03 (20270206000000) is not Phase 3: replaces the two closure functions only, tested in fin-fix-03-close-without-voucher-test.sql with its own rollback script.
# ROS-02 (20270205000000) is not Phase 3: additive, off without a settings row, tested in chat-document-search-test.sql with its own rollback script.
# ORDER-SHEET-SNAPSHOT (20270208000000) is not Phase 3: sales snapshot plus one trigger, tested in order-sheet-snapshot-test.sql with its own rollback script.
# FLOW-LANES-01 (20270209000000) is not Phase 3: additive column and off-by-default switch, tested in flow-lanes-01-test.sql with its own rollback script.
# FLOW-TURN-01 (20270211000000) is not Phase 3: one leased table and three functions, tested by qa/flow-turns/run.sh.
# FLOW-LANES-02 (20270212000000) is not Phase 3: off with the lane switch, tested in flow-lanes-02-test.sql with its own rollback script.
# FLOW-QUEUE-01 (20270213000000) is not Phase 3: one table, unused without follow-up lanes, tested by qa/flow-turns/run.sh.
# flow-queue-02 (20270214000000) is not Phase 3: extends the queue table, unused without follow-up lanes, tested by qa/flow-turns/run.sh.
# flow-roles-01 (20270215000000) is not Phase 3: one configuration table, read only by follow-up lane accounts; rollback in supabase/rollback.
# flow-reminder-01 (20270216000000) is not Phase 3: payment reminder lane and seller pause; inert while every account is off; rollback in supabase/rollback.
# flow-drain-01 (20270217000000) is not Phase 3: draining refuses new second runs; two audit columns; inert while no account drains; rollback in supabase/rollback.
# flow-reminder-02 (20270218000000) is not Phase 3: reminder survives a confirmation only for an opted-in account and one open order; off by default; rollback in supabase/rollback.
# PICKUP-AGE-TAGS (20270219000000) is not Phase 3: system contact tags, off without a settings row, tested in pickup-age-tags-test.sql with its own rollback script.
# CAMPAIGN-SELLERS (20270220000000) is not Phase 3: assigns nothing until a campaign has a seller, tested in campaign-seller-test.sql with its own rollback script.
# SHALOM-PACKAGING-NOTICE (20270221000000) is not Phase 3: off by default, two new tables, tested in shalom-packaging-notice-test.sql; rollback = switch off.
# CLOSE-FOLLOWUP (20270222000000) is not Phase 3: off by default, tested in admin-close-followup-test.sql with its own rollback script.
# ORDER-SCHEDULED-MSG (20270223000000) is not Phase 3: off by default, tested in order-scheduled-messages-test.sql with its own rollback script.
# CHAT-SCHEDULED-MSG (20270224000000) is not Phase 3: only makes order_id optional, tested in chat-scheduled-messages-test.sql.
# CALL-ROUTE (20270225000000) is not Phase 3: one trigger and three columns on call sessions, tested in whatsapp-call-routing-test.sql with its own rollback script.
# CHAT-SCHEDULED-MSG-02 (20270226000000) is not Phase 3: off by default per number, tested in bsuid-scheduled-messages-test.sql with its own rollback script.
# INBOX-RLS-01 (20270227000000) is not Phase 3: one SELECT policy and its helper, tested in inbox-contacts-policy-test.sql with its own rollback script.
# WACRM-PERF-02 (20270228000000) is not Phase 3: one SELECT policy and its helper, tested in inbox-conversations-stage-set-test.sql with its own rollback script.
# WACRM-PERF-03 (20270228000001, 20270228000002) is not Phase 3: message and automation-log policies and three indexes, tested in dashboard-rls-test.sql with their own rollback scripts.
# Dashboard aggregates (20270301000000) are not Phase 3: two read-only functions, tested in dashboard-message-aggregates-test.sql with their own rollback script.
# Dashboard chart plan (20270302000000) is not Phase 3: one setting on two functions, tested in dashboard-chart-plan-test.sql with its own rollback script.
# Confirmed-list inclusions (20270303000000) are not Phase 3: one inert table, tested in confirmed-order-list-inclusions-test.sql with its own rollback script.
added="$(git diff --name-only --diff-filter=A "$prod" HEAD -- supabase/migrations | grep -v -e '20270128000000_fin08_historical_paid_at' -e '20270129000000_closed_order_stops_tracking' -e '20270130000000_admin_close_eligibility' -e '20270131000000_shalom_closed_order_entry_guards' -e '20270201000000_shalom_poll_diagnostics' -e '20261224000002_shalom_historical_silent_initial.sql$' -e '20270125000000_order_recipient_phone.sql$' -e '20270127000000_bsuid_logistics_auto_authorize.sql$' -e '20270202000000_inbox_order_states_early_filter.sql$' -e '20270202000001_logistics_history_owner_authorization.sql$' -e '20270202000002_inbox_conversations_order_index.sql$' -e '20270203000000_bsuid_manual_templates.sql$' -e '20270204000000_flow_deferred_destination.sql$' -e '20270205000000_chat_document_search.sql$' -e '20270206000000_admin_close_without_voucher.sql$' -e '20270208000000_order_sheet_snapshots.sql$' -e '20270209000000_flow_run_lanes_foundation.sql$' -e '20270211000000_flow_contact_turns.sql$' -e '20270212000000_flow_followup_behaviour.sql$' -e '20270213000000_flow_inbound_queue.sql$' -e '20270214000000_flow_inbound_queue_outcome.sql$' -e '20270215000000_flow_followup_roles.sql$' -e '20270216000000_flow_reminder_lane.sql$' -e '20270217000000_flow_lanes_draining_and_review.sql$' -e '20270218000000_flow_reminder_after_confirm.sql$' -e '20270219000000_pickup_age_tags.sql$' -e '20270220000000_campaign_seller_assignment.sql$' -e '20270221000000_shalom_packaging_notice.sql$' -e '20270222000000_admin_close_followup.sql$' -e '20270223000000_order_scheduled_messages.sql$' -e '20270224000000_chat_scheduled_messages.sql$' -e '20270225000000_whatsapp_call_inbound_routing.sql$' -e '20270226000000_bsuid_scheduled_messages.sql$' -e '20270227000000_inbox_contacts_policy_initplan.sql$' -e '20270228000000_inbox_conversations_stage_set.sql$' -e '20270228000001_dashboard_rls_set_based.sql$' -e '20270228000002_dashboard_date_indexes.sql$' -e '20270301000000_dashboard_message_aggregates.sql$' -e '20270302000000_dashboard_chart_plan.sql$' -e '20270303000000_confirmed_order_list_inclusions.sql$' | sort)"
apply() { if grep -qE '^CREATE (UNIQUE )?INDEX CONCURRENTLY' "$1"; then psql_ <"$1"; else psql_ -1 <"$1"; fi; }
last="$(tail -1 <<<"$added")"
while read -r f; do
  if [[ "$f" == "$last" ]]; then
    # a failure inside a migration leaves nothing of it
    psql_ <supabase/ci/f3-rollback-fingerprint.sql >/dev/null
    snapshot() { psql_ -Atc "SELECT count(*) || '/' || (SELECT count(*) FROM pg_proc) FROM information_schema.columns WHERE table_schema = 'public'"; }
    was="$(snapshot)"
    if { cat "$f"; echo 'SELECT 1/0;'; } | psql_ -1 >/dev/null 2>&1; then echo "the broken migration did not fail"; exit 1; fi
    [[ "$(snapshot)" == "$was" ]] || { echo "a failed migration left objects behind"; exit 1; }
    echo "F3_FAILED_MIGRATION_LEAVES_NOTHING=PASS"
  fi
  apply "$f" >/dev/null 2>"$work/err" || { echo "failed: $f"; tail -5 "$work/err"; exit 1; }
  # stopped half way: the rollback must run with only part of Phase 3 present (tried inside a transaction, then discarded)
  case "$f" in *20261212000000_*|*20261218000000_*|*20270106000000_*)
    { echo 'BEGIN;'; cat supabase/release/f3-rollback.sql; echo 'ROLLBACK;'; } | psql_ >/dev/null 2>"$work/err" \
      || { echo "rollback fails after $f"; tail -5 "$work/err"; exit 1; }
    echo "F3_ROLLBACK_AFTER_PARTIAL=PASS after $(basename "$f")" ;;
  esac
done <<<"$added"
rows >"$work/rows.after"
diff "$work/rows.before" "$work/rows.after" || { echo "Phase 3 migrations changed existing rows"; exit 1; }
echo "F3_MIGRATIONS_KEEP_EXISTING_ROWS=PASS migrations=$(wc -l <<<"$added")"
fingerprint >"$work/objects.after"
echo "--- what Phase 3 changes in objects production already has:"
diff "$work/objects.before" "$work/objects.after" | awk '/^[<>]/ {print $1, $2, $3, $4}' | sort -u || true

# switches on, as after a gradual activation, so the rollback has something to switch off
psql_ >/dev/null <<'SQL'
INSERT INTO public.logistics_incident_settings (account_id, enabled) SELECT id, TRUE FROM public.accounts;
INSERT INTO public.late_cancellation_settings (account_id, requests_enabled, decisions_enabled, execution_enabled) SELECT id, TRUE, TRUE, TRUE FROM public.accounts;
INSERT INTO public.non_pickup_case_settings (account_id, enabled) SELECT id, TRUE FROM public.accounts;
INSERT INTO public.non_pickup_unit_settings (account_id, enabled) SELECT id, TRUE FROM public.accounts;
SQL
for run in 1 2; do psql_ -1 <supabase/release/f3-rollback.sql >/dev/null; done
fingerprint >"$work/objects.rolled"
# the concurrent indexes are additive and are left in place; everything else must be as before
diff <(grep -v '_detect_.*_idx' "$work/objects.before") <(grep -v '_detect_.*_idx' "$work/objects.rolled") || { echo "rollback did not restore the pre-existing objects"; exit 1; }
rows >"$work/rows.rolled"
diff "$work/rows.before" "$work/rows.rolled" || { echo "rollback changed existing rows"; exit 1; }
[[ "$(psql_ -Atc "SELECT count(*) FROM public.late_cancellation_settings WHERE execution_enabled OR requests_enabled OR decisions_enabled")" == 0 ]] || { echo "switches left on"; exit 1; }
[[ "$(psql_ -Atc "SELECT to_regclass('public.late_cancellation_settings') IS NOT NULL")" == t ]] || { echo "the rollback must not drop Phase 3 tables"; exit 1; }
echo "F3_ROLLBACK_WITHOUT_BACKUP=PASS"
