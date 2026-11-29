#!/usr/bin/env bash
# Removes only what this run created. The runner itself is destroyed by GitHub afterwards.
source "$(dirname "$0")/guard.sh"
require_marker
cd "$GITHUB_WORKSPACE"
compose down --volumes --remove-orphans --timeout 10 || true
sudo iptables  -D INPUT -i qaorders0 -j DROP 2>/dev/null || true
sudo ip6tables -D INPUT -i qaorders0 -j DROP 2>/dev/null || true
sudo iptables  -D DOCKER-USER -i qaorders0 ! -o qaorders0 -j DROP 2>/dev/null || true
sudo iptables  -D DOCKER-USER ! -i qaorders0 -o qaorders0 -j DROP 2>/dev/null || true
sudo ip6tables -D FORWARD -i qaorders0 ! -o qaorders0 -j DROP 2>/dev/null || true
case "$QA_DIR" in /home/runner/work/_temp/qa-orders) sudo rm -rf "$QA_DIR" ;; esac
echo "QA_STACK=removed"
