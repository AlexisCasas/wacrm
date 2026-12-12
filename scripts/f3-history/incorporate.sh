#!/usr/bin/env bash
# Registers as incidents EXACTLY the authorized list. DRY RUN unless --commit: the dry run does the same work and rolls it back.
# Needs migration 20270120000000 applied. Writes only incident tables; never an order, payment, shipment or message.
#
#   incorporate.sh <account-uuid> <supervisor-user-uuid> <manifest.json> <authorized-sha256> "<who authorized, when>" [--commit]
#   PSQL="docker exec -i supabase-db psql -U postgres -d postgres" (default)
#
# Idempotent and resumable: batches of 50, one transaction each; running it again registers nothing twice.
set -euo pipefail

account=${1:?account uuid}; actor=${2:?supervisor user uuid}; manifest=${3:?manifest json}; sha=${4:?authorized sha256}; note=${5:?authorization note}
mode=${6:-}
uuid='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
[[ $account =~ $uuid && $actor =~ $uuid ]] || { echo "invalid id" >&2; exit 2; }
[[ $sha =~ ^[0-9a-f]{64}$ ]] || { echo "invalid sha256" >&2; exit 2; }
[[ -z $mode || $mode == --commit ]] || { echo "unknown option $mode" >&2; exit 2; }
items=$(cat "$manifest")
[[ $items != *'$m$'* && $note != *'$n$'* ]] || { echo "unsupported characters" >&2; exit 2; }
read -r -a psql_cmd <<<"${PSQL:-docker exec -i supabase-db psql -U postgres -d postgres}"

call="SELECT public.incorporate_logistics_history('$account', '$actor', \$m\$$items\$m\$::jsonb, '$sha', \$n\$$note\$n\$, 50)"
run() { printf '\\set ON_ERROR_STOP on\nBEGIN;\n%s;\n%s;\n' "$1" "$2" | "${psql_cmd[@]}" -X -qAt; }

if [[ $mode != --commit ]]; then
  echo "DRY RUN (first batch, rolled back):"
  run "$call" ROLLBACK
  echo "Nothing was written. Add --commit to register."
  exit 0
fi
for batch in $(seq 1 40); do
  result=$(run "$call" COMMIT)
  echo "batch $batch: $result"
  [[ $result == *'"has_more": true'* ]] || exit 0
  sleep 2
done
echo "stopped after 40 batches with work left; run again" >&2
exit 1
