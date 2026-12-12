#!/usr/bin/env bash
# QA-01 network isolation. ONLY for a GitHub-hosted runner (it edits the firewall).
#   lock   deny ALL non-loopback egress to processes whose primary group is `qanet`, and all external egress of every container
#   prove  fail unless the denial is demonstrably effective (host processes, Node fetch, containers) and loopback still works
#   run    run a command inside the locked group
#   report print the firewall counters (evidence)
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]] || { echo "refusing: only on a GitHub-hosted runner" >&2; exit 1; }

gid() { getent group qanet | cut -d: -f3; }
locked() { sudo -E setpriv --reuid="$(id -u)" --regid="$(gid)" --groups="$(id -G | tr ' ' ',')" -- env "PATH=$PATH" "HOME=$HOME" "$@"; }
rejected() { sudo iptables -L QA_EGRESS -v -n -x | awk '$3=="REJECT"{s+=$1} END{print s+0}'; }
db_container() { docker ps --format '{{.Names}}' | grep -m1 '^supabase_db_'; }
container_dials() { docker exec "$(db_container)" bash -c 'timeout 8 bash -c "exec 3<>/dev/tcp/1.1.1.1/443"' >/dev/null 2>&1; }

case "${1:-}" in
  lock)
    container_dials && echo "control: container reaches the internet BEFORE the lock" || { echo "control failed: container has no network before the lock" >&2; exit 1; }
    sudo groupadd -f qanet
    for t in iptables ip6tables; do
      sudo "$t" -N QA_EGRESS
      sudo "$t" -A QA_EGRESS -o lo -j RETURN
      sudo "$t" -A QA_EGRESS -j REJECT
      sudo "$t" -I OUTPUT 1 -m owner --gid-owner "$(gid)" -j QA_EGRESS
    done
    sudo iptables -I DOCKER-USER 1 -i br+ ! -o br+ -j REJECT
    sudo iptables -I DOCKER-USER 1 -i docker0 ! -o docker0 -j REJECT
    if sudo ip6tables -L DOCKER-USER -n >/dev/null 2>&1; then
      sudo ip6tables -I DOCKER-USER 1 -i br+ ! -o br+ -j REJECT
      sudo ip6tables -I DOCKER-USER 1 -i docker0 ! -o docker0 -j REJECT
    fi
    ;;
  prove)
    fail() { echo "EGRESS_ISOLATION=FAIL ($1)" >&2; exit 1; }
    curl -sS --max-time 20 -o /dev/null https://api.github.com || fail "positive control: the runner itself has no network"
    # every destination that matters must be refused BY THE FIREWALL (the reject counter moves), not by a DNS accident
    for target in https://graph.facebook.com https://1.1.1.1 https://api.github.com; do
      before="$(rejected)"
      if locked curl -sS --max-time 10 -o /dev/null "$target" 2>/dev/null; then fail "locked process reached $target"; fi
      [[ "$(rejected)" -gt "$before" ]] || fail "no firewall reject recorded for $target"
      echo "blocked by firewall: $target"
    done
    for target in https://shalom.com.pe https://api.shalom.com.pe https://rastrea.shalom.pe; do
      if locked curl -sS --max-time 10 -o /dev/null "$target" 2>/dev/null; then fail "locked process reached $target"; fi
      echo "unreachable: $target"
    done
    locked node -e "fetch('https://graph.facebook.com/v21.0/', {signal: AbortSignal.timeout(10000)}).then(() => process.exit(1), () => process.exit(0))" || fail "Node fetch reached Meta"
    echo "blocked: Node fetch to graph.facebook.com"
    if container_dials; then fail "a container reached the internet"; fi
    echo "blocked: container egress"
    locked curl -sS --max-time 10 -o /dev/null "${LOCAL_URL:?}/auth/v1/health" -H "apikey: ${LOCAL_ANON:?}" || fail "loopback Supabase unreachable"
    leaked="$(env | grep -cE '^(SHALOM_(BASE_URL|API_KEY|EMAIL|PASSWORD|PROVIDER|TRACKING_ENABLED|CUSTOMER_MESSAGES_ENABLED))=' || true)"
    [[ "$leaked" == 0 ]] || fail "Shalom variables are configured"
    echo "EGRESS_ISOLATION=PASS"
    ;;
  run) shift; locked "$@" ;;
  report) sudo iptables -L QA_EGRESS -v -n -x; sudo iptables -L DOCKER-USER -v -n -x ;;
  *) echo "usage: egress.sh lock|prove|run|report" >&2; exit 2 ;;
esac
