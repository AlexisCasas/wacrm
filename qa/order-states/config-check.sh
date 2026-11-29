#!/usr/bin/env bash
# BOOTSTRAP B1: configuration checks on the external runner, after the builds and before any service exists.
# Validates Compose and Caddy, and proves that the application image carries no server-side secret.
# Every unexpected condition (no sh, no grep, other layout, unreadable file, tool error) is NO-GO with its reason.
source "$(dirname "$0")/guard.sh"
require_marker
cd "$GITHUB_WORKSPACE"

compose config --quiet
compose config --format json | node -e '
  const c = JSON.parse(require("fs").readFileSync(0, "utf8"))
  const bad = []
  const net = c.networks.qa
  if (net.internal !== true) bad.push("network is not internal")
  if (net.enable_ipv6 === true) bad.push("ipv6 enabled")
  for (const [name, s] of Object.entries(c.services)) {
    if (s.ports?.length) bad.push(name + ": ports")
    if (s.privileged || s.network_mode || s.pid || s.extra_hosts) bad.push(name + ": privileged/network_mode/pid/extra_hosts")
    if (Object.keys(s.networks ?? {}).join() !== "qa") bad.push(name + ": networks")
    if ((s.volumes ?? []).some((v) => String(v.source).includes("docker.sock"))) bad.push(name + ": docker socket")
  }
  if (Object.keys(c.volumes ?? {}).length) bad.push("named volumes")
  if (bad.length) { console.error("FAIL compose: " + bad.join("; ")); process.exit(1) }
  console.log("PASS compose")
'

docker run --rm --pull never --network none --label "com.docker.compose.project=$QA_PROJECT" \
  -v "$GITHUB_WORKSPACE/qa/order-states/Caddyfile:/etc/caddy/Caddyfile:ro" \
  caddy:2-alpine caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
echo "PASS caddy"

# Runs inside the image. Exit: 10 found, 11 not found, 20 layout, 21 tools, 22 search error. Never prints the value.
scan='
  command -v grep >/dev/null && command -v find >/dev/null || { echo "grep or find missing"; exit 21; }
  [ -d /app ] && [ -f /app/server.js ] && [ -d /app/.next/server ] && [ -d /app/.next/static ] || { echo "unexpected /app layout"; exit 20; }
  [ -n "$NEEDLE" ] || { echo "empty search value"; exit 22; }
  n=$(find /app -type f | wc -l) || exit 22
  [ "$n" -gt 0 ] || { echo "no files under /app"; exit 20; }
  rc=0; grep -rqF -- "$NEEDLE" /app || rc=$?
  echo "searched $n files, grep exit $rc"
  case $rc in 0) exit 10 ;; 1) exit 11 ;; *) exit 22 ;; esac
'
# $1 = name in qa.env, $2 = expected result (10 found | 11 not found)
search() {
  local rc=0 out
  NEEDLE="$(grep "^$1=" "$QA_DIR/qa.env" | cut -d= -f2-)" || die "NO-GO: $1 is not in qa.env"
  [ -n "$NEEDLE" ] || die "NO-GO: $1 is empty"
  export NEEDLE
  out="$(docker run --rm --pull never --network none --user 0 --label "com.docker.compose.project=$QA_PROJECT" -e NEEDLE \
    --entrypoint sh qa-orders-app:run -c "$scan" 2>&1)" || rc=$?
  unset NEEDLE
  echo "scan $1: exit=$rc ${out}"
  [ "$rc" = "$2" ] || die "NO-GO: image scan for $1 returned $rc, expected $2 (10 found, 11 not found, 20 layout, 21 tools, 22 search error, other = container or shell failed)"
}

# Positive control first: the public anon key IS in the application, so the search is able to find things.
search QA_ANON_KEY 10
# Server-side secrets: neither in the image files nor in its metadata and history.
inspect="$(docker image inspect qa-orders-app:run)" || die "NO-GO: cannot inspect the image"
history="$(docker history --no-trunc qa-orders-app:run)" || die "NO-GO: cannot read the image history"
[ -n "$inspect" ] && [ -n "$history" ] || die "NO-GO: empty image metadata"
for name in QA_SERVICE_KEY ENCRYPTION_KEY META_APP_SECRET QA_PG_PASSWORD QA_JWT_SECRET QA_PASSWORD; do
  search "$name" 11
  value="$(grep "^$name=" "$QA_DIR/qa.env" | cut -d= -f2-)"
  rc=0
  grep -qF -- "$value" <<<"$inspect
$history" || rc=$?
  [ "$rc" = 1 ] || die "NO-GO: $name is in the image metadata, or the search failed (grep $rc)"
  echo "PASS image has no $name"
done
echo "QA_CONFIG=PASS"
