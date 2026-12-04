#!/usr/bin/env bash
set -euo pipefail
base=0e0977d17f5fab02041622feeccd3b3cf7e65c03
git merge-base --is-ancestor "$base" HEAD
actual="$(git diff --name-only "$base" HEAD)"
allowed='^(.github/workflows/perf03a-integration.yml|.github/workflows/perf01-inbox-qa.yml|src/components/inbox/conversation-list.tsx|src/components/inbox/conversation-list.search.test.tsx|scripts/qa/inbox-cpu-1b/(apply|retire|run).sh|scripts/ops/perf03a/(index.sql|verify-scope.sh)|docs/ops/PERF-03A-RELEASE.md)$'
unexpected="$(printf '%s\n' "$actual" | grep -Ev "$allowed" || true)"
[ -z "$unexpected" ] || { echo "Unexpected release files:"; printf '%s\n' "$unexpected"; exit 1; }
git diff --exit-code "$base" HEAD -- supabase src/lib/orders src/app/api
# Verify exact frontend and tested SQL scripts against immutable reviewed blobs.
for file in src/components/inbox/conversation-list.tsx src/components/inbox/conversation-list.search.test.tsx; do
  [ "$(git rev-parse HEAD:"$file")" = "$(git rev-parse 9e2841f8313d05b52d8f8cd93fc4021c5ce3edc9:"$file")" ] || exit 1
done
for file in scripts/qa/inbox-cpu-1b/apply.sh scripts/qa/inbox-cpu-1b/retire.sh scripts/qa/inbox-cpu-1b/run.sh; do
  [ "$(git rev-parse HEAD:"$file")" = "$(git rev-parse 0eb3606368c066aa56f4141ef5b168d06ac420f1:"$file")" ] || exit 1
done
statement=$(sed '/^[[:space:]]*--/d' scripts/ops/perf03a/index.sql | tr '\n' ' ' | tr -s '[:space:]' ' ' | sed 's/^ *//;s/ *$//')
[ "$statement" = 'create index concurrently idx_conversations_account_last_message_id on public.conversations (account_id, last_message_at desc, id);' ]
echo PERF03A_SCOPE=PASS
