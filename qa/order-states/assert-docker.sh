#!/usr/bin/env bash
# Configuration proofs for every running service, plus a real network probe from inside each one's network namespace.
# Usage: assert-docker.sh <service>...
source "$(dirname "$0")/guard.sh"
require_marker
net="${QA_PROJECT}_qa"

[ "$(docker network inspect -f '{{.Internal}} {{.EnableIPv6}} {{.Driver}}' "$net")" = "true false bridge" ] || die "network is not internal IPv4 bridge"
[ "$(docker network inspect -f '{{index .Options "com.docker.network.bridge.name"}}' "$net")" = qaorders0 ] || die "unexpected bridge"
sudo iptables  -C INPUT -i qaorders0 -j DROP
sudo ip6tables -C INPUT -i qaorders0 -j DROP
sudo iptables  -C DOCKER-USER -i qaorders0 ! -o qaorders0 -j DROP
sudo iptables  -C DOCKER-USER ! -i qaorders0 -o qaorders0 -j DROP
sudo ip6tables -C FORWARD -i qaorders0 ! -o qaorders0 -j DROP
if pgrep -x docker-proxy >/dev/null; then die "a docker-proxy process exists (something is published)"; fi

for service in "$@"; do
  id="$(compose ps -q "$service")"
  [ -n "$id" ] || die "$service is not running"
  shape="$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}};{{end}}|{{len .HostConfig.PortBindings}}|{{.HostConfig.Privileged}}|{{.HostConfig.PidMode}}|{{.HostConfig.PublishAllPorts}}' "$id")"
  [ "$shape" = "$net;|0|false||false" ] || die "$service has an unexpected network, port or privilege setting"
  [ -z "$(docker port "$id")" ] || die "$service publishes a port"
  mounts="$(docker inspect -f '{{range .Mounts}}{{.Source}};{{end}}' "$id")"
  if grep -q 'docker.sock' <<<"$mounts"; then die "$service mounts the docker socket"; fi
  echo "PASS config $service"
  # The sidecar shares the service's network namespace, so it works for images without a shell or any client tool.
  docker run --rm --pull never --network "container:$id" --cap-drop ALL \
    --label "com.docker.compose.project=$QA_PROJECT" \
    -v "$GITHUB_WORKSPACE/qa/order-states/probe.mjs:/qa/probe.mjs:ro" \
    qa-orders-runner:run node /qa/probe.mjs closed || die "$service can reach something it must not, or the probe was inconclusive"
  echo "PASS network $service"
done
