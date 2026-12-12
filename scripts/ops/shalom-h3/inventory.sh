#!/usr/bin/env bash
# Read-only, no provider requests; aggregate output. Never enable flags or call apply.
set -euo pipefail
account="${1:-}"
[[ "$account" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || { echo "explicit account UUID required" >&2; exit 2; }
: "${DATABASE_URL:?set DATABASE_URL in a private environment}"
command -v jq >/dev/null
root="$(cd "$(dirname "$0")/../../.." && pwd)"
result="$(psql "$DATABASE_URL" -X -qAt -v ON_ERROR_STOP=1 -v account="$account" -f "$root/scripts/ops/shalom-h3/inventory.sql")"
jq -e '.transaction_read_only=="on" and .flags.account_exists==true and .validated_total==.classified_total and .validated_total==([.outcomes[]]|add // 0)' <<<"$result" >/dev/null
jq . <<<"$result"
