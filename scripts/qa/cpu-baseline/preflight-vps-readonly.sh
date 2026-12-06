#!/bin/sh
# CPU-01 / CPU-02 read-only capacity snapshot for authorized VPS operators.
# No database credentials, no queries against customer rows, no deploy/restart/backup.
set -eu
if [ "${1:-}" != "--read-only" ]; then
  echo "Usage: sh scripts/qa/cpu-baseline/preflight-vps-readonly.sh --read-only" >&2
  exit 2
fi
echo "WACRM_CPU_PREFLIGHT=READ_ONLY"
echo "UTC_DATE: $(date -u '+%Y-%m-%dT%H:%M:%SZ')"
echo "HOST_CPUS:"
nproc 2>/dev/null || true
echo "UPTIME:"
uptime 2>/dev/null || true
echo "LOAD_AVERAGE:"
cat /proc/loadavg 2>/dev/null || true
echo "MEMORY:"
free -m 2>/dev/null || true
echo "SWAP_AND_CPU_SAMPLE:"
if command -v vmstat >/dev/null 2>&1; then vmstat 1 5 || true; fi
echo "DISK:"
df -h / 2>/dev/null || true
echo "DOCKER_RUNNING_CONTAINERS: name,image,status only"
if command -v docker >/dev/null 2>&1; then
  docker ps --format 'name={{.Names}} image={{.Image}} status={{.Status}}' 2>/dev/null || true
  echo "DOCKER_STATS_ONE_SHOT:"
  docker stats --no-stream --format 'name={{.Name}} cpu={{.CPUPerc}} memory={{.MemUsage}} pids={{.PIDs}}' 2>/dev/null || true
else
  echo "docker unavailable"
fi
echo "END_READ_ONLY_SNAPSHOT"
