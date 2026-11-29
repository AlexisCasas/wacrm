# Sporadic 503 between the gateway (Envoy) and PostgREST

**Status: proposal. Nothing here has been applied.** The repository does not deploy the gateway; its files live in
`/opt/apps/supabase/volumes/api/envoy/` on the production host.

## Evidence (read-only, 2026-11-29)

Envoy `v1.39.0`, PostgREST `v14.12`. `cluster.rest` counters 17 h after the last start:

| Counter | Value |
| --- | --- |
| `upstream_rq_total` | 1 241 097 |
| `upstream_rq_503` | 14 |
| `upstream_cx_destroy_remote_with_active_rq` | 14 |
| `upstream_cx_total` | 8 578 |
| `upstream_cx_destroy_remote` | 8 350 |
| `upstream_cx_destroy_local` | 220 |
| `upstream_cx_idle_timeout` | 0 |
| `upstream_cx_connect_fail` | 0 |

- Almost every upstream connection is closed by PostgREST, never by an Envoy idle timeout. The `rest` cluster sets none, and Envoy's
  default is 1 hour.
- PostgREST v14.12 does not change Warp's server timeout (default 30 s) in `App.hs`.
- In a 53-minute slice of the access log there were 4 responses 503 among about 80 000 `/rest/v1/` requests: 2
  `POST rpc/inbound_dispatch_begin`, 1 `GET whatsapp_config`, 1 `HEAD order_shipment_alerts`.

**Hypothesis (not proven in production):** Envoy reuses a pooled connection at the moment PostgREST closes it for being idle. The CI
job `Gateway rest idle timeout` checks the premise with the production versions (who closes an idle connection, and when). It does
not reproduce the race; only the production counters after the change can confirm the fix.

First run of that job (2026-11-29, one connection per path): PostgREST closed an idle connection after 58.2 s; with today's cluster
settings Envoy recorded it as a remote close, and with the proposed block Envoy's own idle timeout closed it first
(`upstream_cx_idle_timeout` 1, `upstream_cx_destroy_remote` 0).

## Proposed change

One block in the `rest` cluster of `cds.yaml` ([patch](cds-rest-idle-timeout.patch)):

```yaml
typed_extension_protocol_options:
  envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
    '@type': type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
    common_http_protocol_options:
      idle_timeout: 15s
    explicit_http_config:
      http_protocol_options: {}   # HTTP/1.1 upstream, as today
```

15 s is half of Warp's 30 s, so Envoy retires a connection well before PostgREST would. Cost: more connections opened between two
containers on the same host. It covers every method, including the `POST` RPCs, and changes no request semantics.

### Gateway retry: not proposed

| Option | Why not now |
| --- | --- |
| `retry_policy` for `GET` / `HEAD` | postgrest-js (app server and browser) already retries those on 503, up to 3 times. |
| `retry_on: reset` for every method | The lost request may have run. Repeating inserts or counter RPCs at the gateway is unsafe. |
| `retry_on: reset-before-request` | Only retries requests whose headers were never sent; it is not shown to cover this reset. |

The application change in the same pull request retries selected idempotent calls and is independent: either can ship first.

## Apply (needs explicit authorisation and a low-traffic window)

Restarting `supabase-envoy` interrupts **the whole Supabase API** (auth, REST, storage, realtime websockets) for a few seconds. Meta
redelivers webhooks that fail meanwhile. `cds.yaml` is a single-file bind mount: Envoy does not reload an in-place edit, and a tool
that replaces the file (new inode) is not seen by the running container. Write over the existing file.

1. Record the baseline (read-only):

```bash
docker exec supabase-envoy bash -c 'exec 3<>/dev/tcp/127.0.0.1/9901; printf "GET /stats?filter=cluster.rest.upstream_ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n" >&3; cat <&3' | grep -E 'upstream_(rq_total|rq_503|cx_total|cx_idle_timeout|cx_connect_fail|cx_destroy)'
```

2. Check that no other pending edit would be picked up by the restart. On 2026-11-29 `sha256sum cds.yaml` was
   `1d7514b891370ed27c25911df008887402e16ab09273e6e433225bb7f09f7905`.

```bash
ls -l --time-style=full-iso /opt/apps/supabase/volumes/api/envoy/
```

3. Back up, then prepare the new file outside the mount. `PATCH` is the absolute path of `cds-rest-idle-timeout.patch`.

```bash
cd /opt/apps/supabase && cp -p volumes/api/envoy/cds.yaml /root/cds.yaml.before-rest-idle-timeout
```

```bash
cp /root/cds.yaml.before-rest-idle-timeout /root/cds.yaml.new && patch /root/cds.yaml.new "$PATCH"
```

4. Write it over the mounted file (same inode) and validate inside the running container. Validation does not affect the running proxy.

```bash
cat /root/cds.yaml.new > /opt/apps/supabase/volumes/api/envoy/cds.yaml
```

```bash
docker exec supabase-envoy envoy --mode validate -c /etc/envoy/envoy.yaml
```

If validation fails, run the first rollback command and stop: the running proxy never loaded the change.

5. Restart only the gateway and check it.

```bash
docker restart supabase-envoy
```

```bash
docker inspect --format '{{.State.Health.Status}}' supabase-envoy
```

Then confirm the app loads, sign-in works, the inbox updates in real time and an inbound test message is processed.

## Verify

Counters restart at zero. After 24 to 48 h of normal traffic, with the command from step 1:

| Signal | Expected |
| --- | --- |
| `upstream_cx_idle_timeout` | grows |
| `upstream_cx_destroy_remote` | near 0 (before: 8 350 in 17 h) |
| `upstream_cx_destroy_remote_with_active_rq`, `upstream_rq_503` | 0 (before: 14 in 17 h) |
| `[dispatch-ledger] begin unavailable` in the app log | no new lines |

If 503s continue with `destroy_remote_with_active_rq` still matching them, the hypothesis is wrong or incomplete: roll back and look at
PostgREST around those timestamps.

## Rollback

```bash
cat /root/cds.yaml.before-rest-idle-timeout > /opt/apps/supabase/volumes/api/envoy/cds.yaml
```

```bash
docker restart supabase-envoy
```

## Not covered

- Updating the self-hosted Supabase stack may overwrite `cds.yaml`.
- The other gateway on the host (`supabase-spa-gateway`) was not examined.
