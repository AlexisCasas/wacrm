#!/usr/bin/env bash
# Prints the DB URL of the DISPOSABLE local Supabase of this runner; refuses anything that is not 127.0.0.1 (never a VPS, never Supabase Cloud).
set -euo pipefail
url="$(supabase status -o env | awk -F= '$1 == "DB_URL" { gsub(/^"/, "", $2); gsub(/"$/, "", $2); print $2 }')"
if [[ -z "$url" || "$url" != postgresql://postgres:*@127.0.0.1:*/* ]]; then
  echo "refusing: the database is not the local disposable one" >&2
  exit 1
fi
printf '%s' "$url"
