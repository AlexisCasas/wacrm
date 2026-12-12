#!/usr/bin/env bash
# Only fake Docker. Proves the gate fails closed and does not call Docker exec/start.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
export F3_FAKE_DOCKER_CALLS="$tmp/calls"
cat >"$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
echo "$*" >> "$F3_FAKE_DOCKER_CALLS"
[[ "$1" == inspect && "$2" == --format && "$#" == 4 ]] || exit 8
name="$4"
case "$name" in qa-app|qa-db|prod-app|prod-db) : ;; *) exit 9 ;; esac
case "$3" in
  '{{.Id}}') echo "fake-id-$name" ;;
  *'.NetworkSettings.Networks'*) 
    if [[ "${F3_MOCK_SHARED_NETWORK:-0}" == 1 ]]; then echo "shared-net"; elif [[ "$name" == qa-* ]]; then echo "qa-net"; else echo "prod-net"; fi ;;
  *'.Mounts'*) 
    if [[ "${F3_MOCK_SHARED_MOUNT:-0}" == 1 ]]; then echo "volume:/shared/data"; elif [[ "$name" == qa-* ]]; then echo "volume:/qa/data/$name"; else echo "volume:/prod/data/$name"; fi ;;
  *'.NetworkSettings.Ports'*) 
    if [[ "${F3_MOCK_SHARED_PORT:-0}" == 1 ]]; then echo "127.0.0.1:55100"; elif [[ "$name" == qa-* ]]; then echo "127.0.0.1:55100"; else echo "127.0.0.1:3000"; fi ;;
  *) exit 10 ;;
esac
MOCK
chmod 700 "$tmp/bin/docker"
PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-isolation-compare-readonly.sh" "qa-app,qa-db" "prod-app,prod-db" >"$tmp/safe"
grep -Fxq 'RESULT=REVIEW_REQUIRED: no common resources observed among listed containers' "$tmp/safe"
grep -Fxq 'CONCLUSION=NO-GO' "$tmp/safe"
if PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-isolation-compare-readonly.sh" "qa-app,qa-db" "prod-app,qa-db" >"$tmp/duplicate"; then
  echo 'Expected cross-listed-container block' >&2; exit 1
fi
grep -Fq 'RESULT=BLOCKED: duplicate/cross-listed container name' "$tmp/duplicate"
if PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-isolation-compare-readonly.sh" "qa-app,qa-db" "prod-app,unknown" >"$tmp/missing"; then
  echo 'Expected missing-container block' >&2; exit 1
fi
grep -Fq 'RESULT=BLOCKED: unknown container' "$tmp/missing"
# Shared networks, mounts and ports must return a nonzero exit code (never false PASS).
for resource in NETWORK MOUNT PORT; do
  if env "F3_MOCK_SHARED_$resource=1" PATH="$tmp/bin:$PATH" bash "$root/scripts/qa/f3-qa-isolation-compare-readonly.sh" "qa-app,qa-db" "prod-app,prod-db" >"$tmp/shared-$resource"; then
    echo "Shared $resource incorrectly accepted" >&2; exit 1
  fi
  grep -Fxq 'RESULT=BLOCKED: shared Docker resources require operator investigation' "$tmp/shared-$resource"
  grep -Fxq 'CONCLUSION=NO-GO' "$tmp/shared-$resource"
  case "$resource" in
    NETWORK) grep -Fxq 'SHARED_DOCKER_NETWORKS=1' "$tmp/shared-$resource" ;;
    MOUNT) grep -Fxq 'SHARED_MOUNT_SOURCES=1' "$tmp/shared-$resource" ;;
    PORT) grep -Fxq 'SHARED_PUBLISHED_HOST_PORTS=1' "$tmp/shared-$resource" ;;
  esac
done
if grep -Ev '^inspect --format ' "$tmp/calls"; then
  echo 'Unexpected Docker operation' >&2; exit 1
fi
echo 'F3_00_DOCKER_ISOLATION_MOCK=PASS (no VPS accessed; result stays NO-GO)'
