#!/usr/bin/env bash
# Runs even after a failure. Publishes ONLY redacted text.
source "$(dirname "$0")/guard.sh"
require_marker
cd "$GITHUB_WORKSPACE"
for s in db auth rest storage gw app appbase; do
  compose logs --no-color --tail 600 "$s" > "$QA_DIR/raw/$s.log" 2>&1 || true
done
node qa/pr188/redact.mjs "$QA_DIR"
other="$(find "$QA_DIR/evidence" -type f ! -name '*.log' ! -name '*.txt' ! -name '*.tsv')"
if [ -n "$other" ]; then rm -rf "$QA_DIR/evidence"; die "unexpected file type in evidence"; fi
echo "QA_EVIDENCE=ready"
