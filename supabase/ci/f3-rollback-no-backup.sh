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
added="$(git diff --name-only --diff-filter=A "$prod" HEAD -- supabase/migrations | grep -v -e '20270128000000_fin08_historical_paid_at' -e '20270129000000_closed_order_stops_tracking' -e '20270130000000_admin_close_eligibility' -e '20270131000000_shalom_closed_order_entry_guards' -e '20270201000000_shalom_poll_diagnostics' -e '20261224000002_shalom_historical_silent_initial.sql$' -e '20270125000000_order_recipient_phone.sql$' -e '20270127000000_bsuid_logistics_auto_authorize.sql$' -e '20270202000000_inbox_order_states_early_filter.sql$' -e '20270202000001_logistics_history_owner_authorization.sql$' -e '20270202000002_inbox_conversations_order_index.sql$' -e '20270203000000_bsuid_manual_templates.sql$' | sort)"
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
 -e '20270203000000_bsuid_manual_templates.sql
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
 | sort)"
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
