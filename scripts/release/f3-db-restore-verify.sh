#!/usr/bin/env bash
# Restores a backup of f3-db-backup.sh into a NEW database of an ISOLATED container and proves it: checksums, a restore that stops at the
# first error, and the same row counts. Never restores over an existing database and refuses the production container by name.
# The counts are taken after the dump, so on a source that keeps receiving writes they may differ: stop writers, or review the listed rows.
# Usage: f3-db-restore-verify.sh <backup-dir> <isolated-container> <new-database>
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dir="${1:?backup dir}"; container="${2:?isolated container}"; db="${3:?new database name}"
[[ "$container" != "supabase-db" ]] || { echo "refused: that is the production database container" >&2; exit 2; }
(cd "$dir" && sha256sum -c --quiet SHA256SUMS)
psql_() { docker exec -i "$container" psql -U supabase_admin -h /var/run/postgresql -X -qAt -v ON_ERROR_STOP=1 "$@"; }
[[ -z "$(psql_ -d postgres -c "SELECT 1 FROM pg_database WHERE datname = '$db'")" ]] || { echo "refused: database $db exists" >&2; exit 2; }
# roles first; "already exists" is expected on an image that ships them, anything else stops the drill
errors="$(psql_ -d postgres -v ON_ERROR_STOP=0 <"$dir/globals.sql" 2>&1 >/dev/null | grep -E 'ERROR' | grep -vE 'already exists|reserved role|permission denied to alter' || true)"
[[ -z "$errors" ]] || { echo "globals failed:" >&2; echo "$errors" >&2; exit 1; }
psql_ -d postgres -c "CREATE DATABASE \"$db\" TEMPLATE template0"
docker exec -i "$container" pg_restore -U supabase_admin -h /var/run/postgresql -d "$db" --exit-on-error <"$dir/database.dump"
diff <(psql_ -d "$db" <"$here/f3-row-counts.sql") "$dir/row-counts.txt" || { echo "RESTORE_COUNTS=DIFFERENT" >&2; exit 1; }
echo "RESTORE_VERIFIED $db tables=$(wc -l <"$dir/row-counts.txt")"
