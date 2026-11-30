#!/usr/bin/env bash
# Host firewall for the QA bridge, installed BEFORE any QA service exists: containers reach each other and nothing else, not even the host.
source "$(dirname "$0")/guard.sh"
require_marker
sudo iptables  -I INPUT -i qaorders0 -j DROP
sudo ip6tables -I INPUT -i qaorders0 -j DROP
sudo iptables  -I DOCKER-USER -i qaorders0 ! -o qaorders0 -j DROP
sudo iptables  -I DOCKER-USER ! -i qaorders0 -o qaorders0 -j DROP
sudo ip6tables -I FORWARD -i qaorders0 ! -o qaorders0 -j DROP
touch "$QA_DIR/isolated"
echo "QA_FIREWALL=installed"
