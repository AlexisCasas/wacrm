#!/usr/bin/env bash
# Stop the QA Next.js server (npx spawns a child, so killing the wrapper pid is not enough).
pkill -f 'next start' 2>/dev/null || true
pkill -f 'next-server' 2>/dev/null || true
for i in $(seq 1 30); do
  curl -s -o /dev/null --max-time 1 http://127.0.0.1:3100/login || { echo "server stopped"; exit 0; }
  sleep 1
done
echo "server still answering on :3100" >&2
exit 1
