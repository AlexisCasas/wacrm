"""CI probe: who closes an idle gateway -> PostgREST connection, and when. Run by .github/workflows/gateway-rest-idle-timeout.yml.

It sends ONE request per path and then waits. No load. It checks the premise of the proposal, not the race itself:
  1. PostgREST closes an idle keep-alive connection on its own;
  2. with today's `rest` cluster Envoy keeps that connection pooled until PostgREST closes it;
  3. with the proposed idle_timeout Envoy closes it first.
"""

import http.client
import sys
import time
import urllib.request

POSTGREST = 3000
ENVOY = {"baseline": (8001, 9001), "proposed": (8002, 9002)}
PROPOSED_IDLE_SECONDS = 15
OBSERVE_SECONDS = 100


def request(port):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    conn.request("GET", "/")
    response = conn.getresponse()
    response.read()
    if response.status != 200:
        sys.exit(f"port {port}: unexpected status {response.status}")
    return conn


def stats(admin_port):
    url = f"http://127.0.0.1:{admin_port}/stats?filter=cluster.rest.upstream_cx_"
    with urllib.request.urlopen(url, timeout=10) as response:
        lines = response.read().decode().splitlines()
    return {k: int(v) for k, v in (line.split(": ") for line in lines if ": " in line) if v.isdigit()}


started = time.monotonic()
# The client side of these connections stays open; only the upstream (Envoy -> PostgREST) side is observed.
held = [request(port) for port, _ in ENVOY.values()]

direct = request(POSTGREST)
idle_from = time.monotonic()
direct.sock.settimeout(OBSERVE_SECONDS)
try:
    closed = direct.sock.recv(1) == b""
except ConnectionResetError:
    closed = True
except TimeoutError:
    closed = False
idle_seconds = time.monotonic() - idle_from
if not closed:
    sys.exit(f"PREMISE REFUTED: PostgREST kept an idle connection open for {idle_seconds:.0f}s")
print(f"PostgREST closed an idle connection after {idle_seconds:.1f}s")

# Warp may take up to twice its 30 s timeout; make sure both Envoys have been idle for longer than that.
time.sleep(max(0.0, 75 - (time.monotonic() - started)))

results = {name: stats(admin) for name, (_, admin) in ENVOY.items()}
for name, values in results.items():
    for key in ("upstream_cx_total", "upstream_cx_idle_timeout", "upstream_cx_destroy_remote", "upstream_cx_destroy_local"):
        print(f"  {name} {key} = {values.get('cluster.rest.' + key, 0)}")


def stat(name, key):
    return results[name].get("cluster.rest." + key, 0)


failures = []
if idle_seconds <= PROPOSED_IDLE_SECONDS:
    failures.append(f"PostgREST closes after {idle_seconds:.1f}s: the proposed {PROPOSED_IDLE_SECONDS}s timeout is not below it")
if stat("baseline", "upstream_cx_destroy_remote") < 1 or stat("baseline", "upstream_cx_idle_timeout") != 0:
    failures.append("baseline: expected PostgREST (remote) to close the pooled connection")
if stat("proposed", "upstream_cx_idle_timeout") < 1 or stat("proposed", "upstream_cx_destroy_remote") != 0:
    failures.append("proposed: expected Envoy to close the pooled connection first")
if failures:
    sys.exit("\n".join(failures))
print("OK: today PostgREST closes first; with the proposed idle_timeout Envoy closes first")
