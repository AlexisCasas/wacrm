#!/usr/bin/env bash
# Applies the 1B migration with guards. One attempt only: it never retries and never drops anything by itself.
# Usage: DB_EXEC="psql ..." is NOT used; the caller exports PSQL (a command that runs psql against the target, reading SQL from stdin or -c/-f).
#   production:  PSQL='docker exec -i supabase-db psql -U postgres -d postgres -X' bash apply.sh <migration.sql>
#   disposable:  PSQL='psql <url> -X' bash apply.sh <migration.sql>
set -uo pipefail
M=${1:?migration file}; : "${PSQL:?}"
IDX=idx_conversations_account_last_message_id
q() { $PSQL -qAt -v ON_ERROR_STOP=1 -c "$1"; }
grep -qiE '^\s*(begin|commit)\b' "$M" && { echo "ABORT: the migration file contains BEGIN/COMMIT"; exit 2; }
# Accept only the audited single statement, ignoring full-line comments.
statement=$(sed '/^[[:space:]]*--/d' "$M" | tr '\n' ' ' | tr -s '[:space:]' ' ' | sed 's/^ *//;s/ *$//' | tr '[:upper:]' '[:lower:]')
[ "$statement" = 'create index concurrently idx_conversations_account_last_message_id on public.conversations (account_id, last_message_at desc, id);' ] || { echo "ABORT: expected exactly the audited CREATE INDEX CONCURRENTLY statement"; exit 2; }
state=$(q "select coalesce((select case when i.indisvalid and i.indisready then 'valid' else 'INVALID' end from pg_index i join pg_class c on c.oid=i.indexrelid where c.relname='$IDX' and c.relnamespace='public'::regnamespace), 'absent')") || exit 2
case "$state" in
  absent) ;;
  valid)   echo "ABORT: $IDX already exists and is valid; nothing to do"; exit 3 ;;
  INVALID) echo "ABORT: $IDX exists but is INVALID (leftover of a failed attempt). Remove it first: retire.sh"; exit 3 ;;
esac
other=$(q "select count(*) from pg_index where not indisvalid") || exit 2
[ "$other" = 0 ] || { echo "ABORT: $other invalid index(es) already present in the database; investigate first"; exit 3; }
echo "preflight ok (index absent, no invalid indexes); applying once, limits: ${PGOPTIONS:-none}"
s=$(date +%s%N)
$PSQL -X -v ON_ERROR_STOP=1 < "$M"; rc=$?
e=$(date +%s%N); echo "psql exit=$rc elapsed_ms=$(( (e-s)/1000000 ))"
state=$(q "select coalesce((select case when i.indisvalid and i.indisready then 'valid' else 'INVALID' end from pg_index i join pg_class c on c.oid=i.indexrelid where c.relname='$IDX' and c.relnamespace='public'::regnamespace), 'absent')")
echo "index state after: $state"
if [ $rc -eq 0 ] && [ "$state" = valid ]; then echo "APPLIED"; exit 0; fi
echo "FAILED: no retry was attempted. If the state is INVALID run retire.sh, then decide with the owner."; exit 1
