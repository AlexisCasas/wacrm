#!/usr/bin/env bash
# After every download and build of third-party code: create the one-run keys and put the anon key (public by design)
# into the built application, in a build with NO network. Nothing is downloaded from here on.
source "$(dirname "$0")/guard.sh"
require_marker
cd "$GITHUB_WORKSPACE"
[ ! -e "$QA_DIR/qa.env" ] || die "keys already exist"
umask 077
node qa/order-states/keys.mjs "$QA_DIR"
anon="$(grep '^QA_ANON_KEY=' "$QA_DIR/qa.env" | cut -d= -f2-)"
[[ "$anon" =~ ^[A-Za-z0-9_.-]+$ ]] || die "anon key missing or malformed"
docker build --network none --pull=false --progress plain -t qa-orders-app:run \
  --build-arg QA_ANON_KEY="$anon" -f qa/order-states/seal.Dockerfile qa/order-states \
  || die "NO-GO: could not place the anon key in the application image (see the SEAL line above)"
echo "QA_SEAL=PASS"
