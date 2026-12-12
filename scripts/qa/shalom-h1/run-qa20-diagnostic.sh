#!/usr/bin/env bash
set -uo pipefail
# Diagnostic only. Enumerate all Shalom test files except H1's separate voucher
# suite, execute each exactly once, and keep running after a failure so the
# summary identifies the failing file. This must NOT turn a FAIL into a PASS.
cd "$(dirname "$0")/../../.."
: "${RUNNER_TEMP:?RUNNER_TEMP is required on CI}"
: "${GITHUB_STEP_SUMMARY:?GITHUB_STEP_SUMMARY is required on CI}"
dir="$RUNNER_TEMP/qa20-diagnostic"
mkdir -p "$dir"
status=0
count=0
failed=0
{
  printf '### QA20 — Shalom test-file diagnosis\n\n'
  printf '| Test file | Exit status |\n|---|---|\n'
} >> "$GITHUB_STEP_SUMMARY"
while IFS= read -r file; do
  [ -n "$file" ] || continue
  count=$((count + 1))
  base="$(basename "$file" .test.ts)"
  log="$dir/$base.log"
  if npx vitest run "$file" --no-file-parallelism --reporter=verbose >"$log" 2>&1; then
    printf '| `%s` | PASS |\n' "$file" >> "$GITHUB_STEP_SUMMARY"
  else
    code=$?
    status=1
    failed=$((failed + 1))
    printf '| `%s` | FAIL (exit %s) |\n' "$file" "$code" >> "$GITHUB_STEP_SUMMARY"
    {
      printf '\n#### Failed: `%s`\n\n' "$file"
      printf 'Last diagnostic lines (full log in artifact):\n\n~~~\n'
      tail -n 75 "$log"
      printf '~~~\n'
    } >> "$GITHUB_STEP_SUMMARY"
  fi
done < <(find src/lib/orders/shalom -maxdepth 1 -name '*.test.ts' ! -name 'voucher-auto-register.qa.test.ts' | LC_ALL=C sort)
printf '\nQA20 test files run: %s; failed: %s\n' "$count" "$failed" >> "$GITHUB_STEP_SUMMARY"
if [ "$count" -lt 10 ]; then
  echo "QA20 ERROR: unexpected test discovery count: $count" >&2
  exit 1
fi
if [ "$status" -ne 0 ]; then
  echo "QA20 FAIL: $failed of $count files failed; see job summary and artifact" >&2
else
  echo "QA20 PASS: all $count files passed"
fi
exit "$status"
