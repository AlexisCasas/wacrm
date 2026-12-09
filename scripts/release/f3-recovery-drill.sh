#!/usr/bin/env bash
# Rehearsal of the Phase 3 recovery plan on SYNTHETIC data, in disposable containers: production-line schema -> backup -> restore ->
# apply Phase 3 on the copy -> discard it and restore the pre-change backup again (the database rollback). Needs the git history.
set -euo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"; cd "$root"
image="${QA_PG_IMAGE:-supabase/postgres:17.6.1.136}"
prod="$(tr -d '[:space:]' <supabase/release/f3-production-line.txt)"
work="$(mktemp -d)"; src="f3drill-src-$$"; dst="f3drill-dst-$$"
cleanup() { docker rm -f "$src" "$dst" >/dev/null 2>&1 || true; git worktree remove --force "$work/prod" >/dev/null 2>&1 || true; rm -rf "$work"; }
trap cleanup EXIT
psql_() { local c="$1" d="$2"; shift 2; docker exec -i -e PGOPTIONS="-c client_min_messages=warning" "$c" psql -U supabase_admin -h /var/run/postgresql -d "$d" -X -q -v ON_ERROR_STOP=1 "$@"; }
for c in "$src" "$dst"; do docker run -d --name "$c" --network none -e POSTGRES_PASSWORD=qa "$image" >/dev/null; done
for c in "$src" "$dst"; do
  ready=0
  for _ in $(seq 1 120); do sleep 1; log="$(docker logs "$c" 2>&1 || true)"
    if grep -q 'PostgreSQL init process complete' <<<"$log" && [[ "$(grep -c 'ready to accept connections' <<<"$log")" -ge 2 ]] && psql_ "$c" postgres -Atc 'select 1' >/dev/null 2>&1; then ready=1; break; fi
  done
  [[ $ready == 1 ]] || { echo "$c did not start" >&2; exit 1; }
done
git worktree add --detach "$work/prod" "$prod" >/dev/null
psql_ "$src" postgres <"$work/prod/qa/flows-safe-save/bootstrap.sql" >/dev/null
for f in "$work"/prod/supabase/migrations/*.sql; do psql_ "$src" postgres <"$f" >/dev/null 2>"$work/migration.err" || { echo "failed: $f"; tail -5 "$work/migration.err"; exit 1; }; done
psql_ "$src" postgres <"$work/prod/qa/flows-safe-save/fixtures.sql" >/dev/null

F3_BACKUP_AUTHORIZED="synthetic drill" bash scripts/release/f3-db-backup.sh "$src" "$work/backup"
bash scripts/release/f3-db-restore-verify.sh "$work/backup" "$dst" f3_restored

added="$(git diff --name-only --diff-filter=A "$prod" HEAD -- supabase/migrations | sort)"
[[ -n "$added" ]] || { echo "no Phase 3 migrations found" >&2; exit 1; }
while read -r f; do psql_ "$dst" f3_restored <"$f" >/dev/null 2>"$work/migration.err" || { echo "failed on the restored copy: $f"; tail -5 "$work/migration.err"; exit 1; }; done <<<"$added"
# nothing production had may lose a row by applying Phase 3
psql_ "$dst" f3_restored -At <scripts/release/f3-row-counts.sql >"$work/after.txt"
missing="$(comm -23 <(sort "$work/backup/row-counts.txt") <(sort "$work/after.txt"))"
[[ -z "$missing" ]] || { echo "rows changed by the Phase 3 migrations:"; echo "$missing"; exit 1; }
echo "PHASE3_ON_RESTORED_COPY=PASS migrations=$(wc -l <<<"$added")"

bash scripts/release/f3-db-restore-verify.sh "$work/backup" "$dst" f3_rolled_back
[[ "$(psql_ "$dst" f3_rolled_back -Atc "SELECT to_regclass('public.late_cancellation_executions') IS NULL")" == "t" ]] || { echo "rollback kept Phase 3 objects"; exit 1; }
echo "F3_RECOVERY_DRILL=PASS"
