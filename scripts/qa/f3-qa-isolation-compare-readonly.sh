#!/usr/bin/env bash
# F3-00 additional Docker metadata comparison; NO database access, exec, writes, or secrets.
# Execute only if separately authorized for read-only VPS inspection.
# Usage: bash scripts/qa/f3-qa-isolation-compare-readonly.sh 'qa-app,qa-db,qa-auth,qa-storage' 'prod-app,prod-db,prod-auth,prod-storage'
# Names must be verified by the operator; this script NEVER establishes an environment is safe.
set -euo pipefail
qa_csv="${1:-}"
prod_csv="${2:-}"
echo 'F3_QA_ISOLATION_COMPARE=NO-GO (read-only metadata check; no QA authorization implied)'
if [[ -z "$qa_csv" || -z "$prod_csv" ]]; then
  echo 'RESULT=BLOCKED: both QA and production container lists are required'
  exit 2
fi
if ! command -v docker >/dev/null 2>&1; then
  echo 'RESULT=BLOCKED: Docker unavailable'
  exit 2
fi
IFS=',' read -r -a qa <<< "$qa_csv"
IFS=',' read -r -a prod <<< "$prod_csv"
if (( ${#qa[@]} < 2 || ${#prod[@]} < 2 )); then
  echo 'RESULT=BLOCKED: include at least app and database in EACH list'
  exit 2
fi
all=("${qa[@]}" "${prod[@]}")
for name in "${all[@]}"; do
  if [[ ! "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]; then
    echo 'RESULT=BLOCKED: invalid container identifier'
    exit 2
  fi
done
declare -A seen=()
for name in "${all[@]}"; do
  if [[ -n "${seen[$name]:-}" ]]; then
    echo 'RESULT=BLOCKED: duplicate/cross-listed container name'
    exit 2
  fi
  seen["$name"]=1
done
for name in "${all[@]}"; do
  # Inspect existence without extracting container environment, logs or database data.
  if ! docker inspect --format '{{.Id}}' "$name" >/dev/null 2>&1; then
    echo "RESULT=BLOCKED: unknown container $name"
    exit 2
  fi
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Read ONLY network names, mount types+source paths and published host ports.
# Full mount paths stay inside temporary files, never printed to CI logs.
for side in qa prod; do
  if [[ "$side" == qa ]]; then names=("${qa[@]}"); else names=("${prod[@]}"); fi
  : >"$tmp/$side.networks"
  : >"$tmp/$side.mounts"
  : >"$tmp/$side.ports"
  for name in "${names[@]}"; do
    docker inspect --format '{{range $name,$entry := .NetworkSettings.Networks}}{{println $name}}{{end}}' "$name" >>"$tmp/$side.networks"
    docker inspect --format '{{range .Mounts}}{{println .Type ":" .Source}}{{end}}' "$name" >>"$tmp/$side.mounts"
    docker inspect --format '{{range $key,$values := .NetworkSettings.Ports}}{{range $values}}{{println .HostIp ":" .HostPort}}{{end}}{{end}}' "$name" >>"$tmp/$side.ports"
  done
  sort -u -o "$tmp/$side.networks" "$tmp/$side.networks"
  sort -u -o "$tmp/$side.mounts" "$tmp/$side.mounts"
  sort -u -o "$tmp/$side.ports" "$tmp/$side.ports"
done
net_count="$(comm -12 "$tmp/qa.networks" "$tmp/prod.networks" | sed '/^$/d' | wc -l | tr -d ' ')"
mount_count="$(comm -12 "$tmp/qa.mounts" "$tmp/prod.mounts" | sed '/^$/d' | wc -l | tr -d ' ')"
port_count="$(comm -12 "$tmp/qa.ports" "$tmp/prod.ports" | sed '/^$/d' | wc -l | tr -d ' ')"
echo "QA_CONTAINERS=${#qa[@]} PROD_CONTAINERS=${#prod[@]}"
echo "SHARED_DOCKER_NETWORKS=$net_count"
echo "SHARED_MOUNT_SOURCES=$mount_count"
echo "SHARED_PUBLISHED_HOST_PORTS=$port_count"
if (( net_count > 0 || mount_count > 0 || port_count > 0 )); then
  echo 'RESULT=BLOCKED: shared Docker resources require operator investigation'
  echo 'CONCLUSION=NO-GO'
  exit 3
else
  echo 'RESULT=REVIEW_REQUIRED: no common resources observed among listed containers'
fi
echo 'LIMITATION=Does not prove database/Auth/Storage credentials, external endpoints, data provenance, host networking or firewall isolation.'
echo 'CONCLUSION=NO-GO'
