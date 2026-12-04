#!/usr/bin/env bash
# F3-00: evidence-only inventory on the WACRM VPS.
# NO deployment, migration, backup, secret read, docker exec or QA boot.
# Run ONLY with separately authorized read-only access. Never paste raw logs/secrets.
set -euo pipefail

if ! command -v docker >/dev/null 2>&1; then
  echo 'F3_00=BLOCKED docker unavailable'
  exit 2
fi

echo 'F3-00 | READ-ONLY / NO-GO UNTIL HUMAN QA ISOLATION REVIEW'
echo 'UTC='"$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo 'DOCKER_SERVER='"$(docker version --format '{{.Server.Version}}' 2>/dev/null || printf 'unavailable')"
echo 'DISK_AVAILABLE='
df -h / | tail -n 1 | awk '{print "filesystem=" $1, "free=" $4, "used=" $5}'
echo 'MEMORY_AVAILABLE='
free -h | awk '/^Mem:/ {print "available=" $7, "total=" $2}'

# Listing Docker metadata never inspects Env, mounts, logs, or database rows.
echo 'ACTIVE_APP_SERVICES:'
docker ps --format '{{.Names}}|{{.Status}}|{{.Image}}' |
  awk -F '|' 'tolower($1) ~ /wacrm|supabase|postgres|postgrest|auth|rest|caddy|dentalpin/ {print "container=" $1, "status=" $2, "image=" $3}'

echo 'F3_QA_NAME_CANDIDATES (unverified; a name is NOT proof of isolation):'
docker ps -a --format '{{.Names}}|{{.Status}}' |
  awk -F '|' 'tolower($1) ~ /(^|[-_])(qa|f3)([-_]|$)/ && tolower($1) ~ /wacrm|supabase|f3|qa/ {print "container=" $1, "status=" $2; found=1} END {if (!found) print "NONE"}'

echo 'WACRM_PRODUCTION_METADATA (do not infer source SHA from tag):'
if docker inspect wacrm-app-1 >/dev/null 2>&1; then
  docker inspect --format 'name={{.Name}} running={{.State.Running}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}unknown{{end}} restart_count={{.RestartCount}} image_id={{.Image}}' wacrm-app-1
  docker inspect --format 'source_revision={{index .Config.Labels "org.opencontainers.image.revision"}}' wacrm-app-1
else
  echo 'WACRM_PRODUCTION_METADATA=UNAVAILABLE'
fi

echo 'OPEN_LISTEN_PORTS (numbers only, no process names):'
if command -v ss >/dev/null 2>&1; then
  ss -ltnH 2>/dev/null | awk '{n=split($4,parts,":"); if (parts[n] ~ /^[0-9]+$/) print "port=" parts[n]}' | sort -u
else
  echo 'PORTS=UNAVAILABLE'
fi

echo 'CONCLUSION=NO-GO'
echo 'REQUIRED_MANUAL_EVIDENCE=QA stack identity; QA DB/Auth/storage/network/ports separation; QA synthetic-only; resource headroom; active production SHA; QA migrations; rollback'
echo 'No changes were requested or made by this script.'
