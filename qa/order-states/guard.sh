#!/usr/bin/env bash
# Sourced by every script. Refuses anything that is not THE authorized ephemeral GitHub-hosted job.
# Environment variables can be forged, so the decision also rests on facts of the machine: hardware vendor, uptime,
# local Docker daemon, and an empty Docker host. Any check that cannot be evaluated refuses.
set -euo pipefail

QA_BRANCH=qa/order-states-external-20261129
die() { echo "QA_GUARD=REFUSED: $*" >&2; exit 1; }

require_environment() {
  [ "${GITHUB_ACTIONS:-}" = true ] && [ "${CI:-}" = true ] || die "not GitHub Actions"
  [ "${RUNNER_ENVIRONMENT:-}" = github-hosted ] || die "not a GitHub-hosted runner"
  [ "${RUNNER_OS:-}" = Linux ] || die "not Linux"
  [ "${GITHUB_REPOSITORY:-}" = AlexisCasas/wacrm ] || die "unexpected repository"
  [ "${GITHUB_EVENT_NAME:-}" = push ] || die "unexpected event"
  [ "${GITHUB_REF:-}" = "refs/heads/$QA_BRANCH" ] || die "unexpected ref"
  [[ "${GITHUB_RUN_ID:-}" =~ ^[0-9]+$ && "${GITHUB_RUN_ATTEMPT:-}" =~ ^[0-9]+$ ]] || die "no run id"
  [[ "${GITHUB_WORKSPACE:-}" == /home/runner/work/* ]] || die "unexpected workspace"
  [[ "${RUNNER_TEMP:-}" == /home/runner/work/_temp* ]] || die "unexpected temp dir"
}

require_machine() {
  [ "$(id -un)" = runner ] || die "unexpected user"
  sudo -n true 2>/dev/null || die "no passwordless sudo"
  # GitHub-hosted Linux runners are fresh Azure VMs.
  [ "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)" = "Microsoft Corporation" ] || die "unexpected hardware vendor"
  local up
  up="$(cut -d. -f1 /proc/uptime)" || die "uptime unknown"
  [[ "$up" =~ ^[0-9]+$ ]] && [ "$up" -lt 7200 ] || die "machine is not freshly booted"
}

require_local_docker() {
  [ -z "${DOCKER_HOST:-}${DOCKER_CONTEXT:-}${DOCKER_CONFIG:-}${DOCKER_TLS_VERIFY:-}" ] || die "docker client is redirected"
  [ "$(docker context show)" = default ] || die "docker context is not default"
  [ "$(docker context inspect default --format '{{.Endpoints.docker.Host}}')" = unix:///var/run/docker.sock ] || die "docker endpoint is not the local socket"
  [ "$(docker info --format '{{.Name}}')" = "$(hostname)" ] || die "docker daemon is another machine"
  [ "$(docker info --format '{{.Swarm.LocalNodeState}}')" = inactive ] || die "swarm is active"
}

require_runner() {
  require_environment
  require_machine
  require_local_docker
  QA_DIR="$RUNNER_TEMP/qa-orders"
  QA_PROJECT="qaorders-$GITHUB_RUN_ID-$GITHUB_RUN_ATTEMPT"
  export QA_DIR QA_PROJECT
}

# Fails if Docker has any network other than the defaults and the ones passed as arguments.
require_only_networks() {
  local all n extra
  all="$(docker network ls --format '{{.Name}}')" || die "cannot list networks"
  for n in $all; do
    case "$n" in bridge|host|none) continue ;; esac
    extra=yes
    local allowed
    for allowed in "$@"; do [ "$n" = "$allowed" ] && extra=no; done
    [ "$extra" = no ] || die "unknown docker network"
  done
}

# First step only: the machine must be empty.
require_pristine() {
  require_runner
  [ ! -e "$QA_DIR" ] || die "state directory already exists"
  local c v p ports
  c="$(docker ps -aq)" || die "docker unavailable"
  v="$(docker volume ls -q)" || die "docker unavailable"
  p="$(docker compose ls -aq)" || die "docker compose unavailable"
  [ -z "$c" ] || die "containers already exist"
  [ -z "$v" ] || die "volumes already exist"
  [ -z "$p" ] || die "compose projects already exist"
  require_only_networks
  ports="$(ss -ltnH | awk '{print $4}')" || die "cannot list sockets"
  if grep -qE ':(80|443|3000|5432|8000|8999|54321|54322)$' <<<"$ports"; then die "a service already listens"; fi
  if ip link show qaorders0 >/dev/null 2>&1; then die "QA bridge already exists"; fi
}

# Later steps: same run, and no container or network that this run did not create.
require_marker() {
  require_runner
  [ "$(cat "$QA_DIR/marker" 2>/dev/null)" = "$QA_PROJECT" ] || die "preflight marker missing or from another run"
  local list foreign
  list="$(docker ps -a --format '{{.Label "com.docker.compose.project"}}|{{.ID}}')" || die "cannot list containers"
  foreign="$(grep -v -e "^$QA_PROJECT|" -e '^$' <<<"$list" || true)"
  [ -z "$foreign" ] || die "foreign containers present"
  require_only_networks "${QA_PROJECT}_qa"
}

compose() {
  docker compose -p "$QA_PROJECT" --env-file "$QA_DIR/qa.env" -f "$GITHUB_WORKSPACE/qa/order-states/compose.yml" "$@"
}
