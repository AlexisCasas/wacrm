#!/usr/bin/env bash
# Rollback of 1B (also the cleanup of a failed attempt). Online: DROP INDEX CONCURRENTLY, one statement, outside a transaction. It never touches data.
set -uo pipefail
: "${PSQL:?}"
$PSQL -X -v ON_ERROR_STOP=1 -c "drop index concurrently if exists public.idx_conversations_account_last_message_id"; rc=$?
echo "retire exit=$rc; remaining: $($PSQL -qAt -c "select count(*) from pg_class where relname='idx_conversations_account_last_message_id'")"; exit $rc
