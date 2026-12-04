#!/usr/bin/env bash
# Test the F3-00 VPS preflight with a deny-by-default fake Docker CLI.
# No Docker daemon, VPS, database, services, or network are accessed.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TEST_ROOT="$(mktemp -d)"
trap 'rm -rf "$TEST_ROOT"' EXIT
mkdir -p "$TEST_ROOT/bin"
export F3_00_DOCKER_CALLS="$TEST_ROOT/docker-calls"
cat >"$TEST_ROOT/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$F3_00_DOCKER_CALLS"
case "$1" in
  version)
    [[ "$#" -eq 3 && "$2" == '--format' ]] || exit 91
    echo '27.0.0'
    ;;
  ps)
    case "$*" in
      "ps --format "*) printf '%s\n' 'wacrm-app-1|Up healthy|synthetic-app' 'dentalpin|Up|synthetic-peer' ;;
      "ps -a --format "*) printf '%s\n' 'wacrm-qa-app|Exited' ;;
      *) exit 92 ;;
    esac
    ;;
  inspect)
    case "$*" in
      'inspect wacrm-app-1') : ;;
      "inspect --format "*) echo 'synthetic metadata' ;;
      *) exit 93 ;;
    esac
    ;;
  *) echo 'FORBIDDEN_DOCKER_ACTION' >&2; exit 94 ;;
esac
DOCKER
chmod 700 "$TEST_ROOT/bin/docker"
# Prepend only the fake Docker executable; the host utilities are read-only.
PATH="$TEST_ROOT/bin:$PATH" bash "$ROOT/scripts/qa/f3-vps-preflight-readonly.sh" >"$TEST_ROOT/output"
grep -Fxq 'CONCLUSION=NO-GO' "$TEST_ROOT/output"
grep -Fq 'REQUIRED_MANUAL_EVIDENCE=QA stack identity' "$TEST_ROOT/output"
grep -Fxq 'container=wacrm-qa-app status=Exited' "$TEST_ROOT/output"
grep -Fq 'container=wacrm-app-1 status=Up healthy image=synthetic-app' "$TEST_ROOT/output"
[[ "$(wc -l <"$F3_00_DOCKER_CALLS")" -eq 6 ]]
# Assert every command actually sent to the mock Docker CLI is allowlisted.
while IFS= read -r command; do
  case "$command" in
    "version --format "*|"ps --format "*|"ps -a --format "*|"inspect wacrm-app-1"|"inspect --format "*) : ;;
    *) echo 'Unexpected Docker operation in preflight' >&2; exit 1 ;;
  esac
done <"$F3_00_DOCKER_CALLS"
if grep -Eq 'GO_FOR_DEPLOY|CONCLUSION=GO|FORBIDDEN_DOCKER_ACTION' "$TEST_ROOT/output"; then
  echo 'F3-00 must never approve deployment' >&2; exit 1
fi
echo 'F3_00_MOCK_READONLY=PASS (synthetic only; VPS isolation is NOT verified)'
