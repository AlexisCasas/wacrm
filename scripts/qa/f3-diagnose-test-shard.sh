#!/usr/bin/env bash
# CI-only: partition precisely the files selected by Vitest --shard=3/4.
# No application services, credentials, database or network needed.
set -euo pipefail
part="${1:?required part 1..4}"
[[ "$part" =~ ^[1-4]$ ]] || { echo 'invalid subgroup' >&2; exit 2; }
mapfile -t discovered < <(npx vitest list --filesOnly --shard=3/4)
files=()
for file in "${discovered[@]}"; do
  [[ "$file" == src/*.test.ts || "$file" == src/*.test.tsx || "$file" == /*/src/*.test.ts || "$file" == /*/src/*.test.tsx ]] ||
    { echo "unexpected test discovery output" >&2; exit 2; }
  files+=("$file")
done
[[ "${#files[@]}" -ge 4 ]] || { echo "too few tests discovered: ${#files[@]}" >&2; exit 2; }
subset=()
for i in "${!files[@]}"; do
  if (( i % 4 == part - 1 )); then subset+=("${files[i]}"); fi
done
[[ "${#subset[@]}" -gt 0 ]] || { echo 'empty diagnostic subgroup' >&2; exit 2; }
echo "F3_SHARD3_SUBGROUP=$part/4 FILES=${#subset[@]} TOTAL=${#files[@]}"
npx vitest run "${subset[@]}"
