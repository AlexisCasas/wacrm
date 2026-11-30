#!/usr/bin/env bash
# One-run keys, then the anon key into both applications in a build with NO network.
source "$(dirname "$0")/guard.sh"
require_marker
cd "$GITHUB_WORKSPACE"
[ ! -e "$QA_DIR/qa.env" ] || die "keys already exist"
umask 077
node qa/pr188/keys.mjs "$QA_DIR"
sed 's#^NEXT_PUBLIC_SITE_URL=.*#NEXT_PUBLIC_SITE_URL=http://appbase:3000#' "$QA_DIR/app.env" > "$QA_DIR/appbase.env"
anon="$(grep '^QA_ANON_KEY=' "$QA_DIR/qa.env" | cut -d= -f2-)"
[[ "$anon" =~ ^[A-Za-z0-9_.-]+$ ]] || die "anon key missing or malformed"
for tag in base cand; do
  docker build --network none --pull=false -t "qa-pr188-app:$tag" \
    --build-arg BASE_IMAGE="qa-pr188-app:$tag-build" --build-arg QA_ANON_KEY="$anon" -f qa/pr188/seal.Dockerfile qa/pr188 \
    || die "could not place the anon key in the $tag image"
done
echo "QA_SEAL=PASS"
