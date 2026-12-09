#!/usr/bin/env bash
# Consistent backup of one PostgreSQL container: custom-format dump (one snapshot), globals, row counts and checksums. Read only on the source.
# NEVER run against production without the owner's explicit authorisation: F3_BACKUP_AUTHORIZED must name it.
# Usage: F3_BACKUP_AUTHORIZED="<who, when>" f3-db-backup.sh <container> <empty-output-dir> [database]
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
container="${1:?container}"; out="${2:?output dir}"; db="${3:-postgres}"
[[ -n "${F3_BACKUP_AUTHORIZED:-}" ]] || { echo "refused: set F3_BACKUP_AUTHORIZED" >&2; exit 2; }
mkdir -p "$out"; [[ -z "$(ls -A "$out")" ]] || { echo "refused: $out is not empty" >&2; exit 2; }
umask 077
docker exec "$container" pg_dump -U supabase_admin -h /var/run/postgresql -d "$db" -Fc >"$out/database.dump"
docker exec "$container" pg_dumpall -U supabase_admin -h /var/run/postgresql --globals-only >"$out/globals.sql"
docker exec -i "$container" psql -U supabase_admin -h /var/run/postgresql -d "$db" -X -qAt -v ON_ERROR_STOP=1 <"$here/f3-row-counts.sql" >"$out/row-counts.txt"
printf '%s\n' "$F3_BACKUP_AUTHORIZED" >"$out/authorization.txt"
(cd "$out" && sha256sum database.dump globals.sql row-counts.txt >SHA256SUMS)
echo "BACKUP_WRITTEN $out"
