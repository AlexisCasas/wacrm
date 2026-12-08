#!/usr/bin/env bash
# Chromium for the browser tests of Phase 3, on a GitHub runner only.
#   install-chromium.sh <path to the playwright CLI>
# The browser download is cached by the workflow. The system packages (`install-deps`, apt) are installed only if the browser does not
# start without them: on ubuntu-24.04 runners it does, and a slow Ubuntu mirror once cost the whole job (3 timeouts on 2026-12-08).
# The launch check keeps this honest: a browser that cannot start fails here, no test is skipped.
set -euo pipefail
bin="$(realpath -s "$1")"
modules="$(dirname "$(dirname "$bin")")"

launch() { (cd "$modules" && timeout 60 node -e "require('playwright').chromium.launch().then((b) => b.close()).catch((e) => { console.error(e.message); process.exit(1) })"); }

"$bin" install chromium
if launch; then
  echo "CHROMIUM=READY (no system packages needed)"
  exit 0
fi
echo "Chromium does not start yet: installing the system packages"
printf 'Acquire::Retries "3";\nAcquire::http::Timeout "20";\nAcquire::https::Timeout "20";\n' | sudo tee /etc/apt/apt.conf.d/80-ci-retries >/dev/null
"$bin" install-deps chromium
launch
echo "CHROMIUM=READY (with system packages)"
