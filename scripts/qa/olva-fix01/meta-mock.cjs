// CI-ONLY preload for the isolated QA server (never part of the image or production).
// Simulates the WhatsApp Cloud API: records the exact payload, really fetches the
// media header link from the disposable Storage to prove it is retrievable, and
// blocks every other non-loopback host. No real Meta/Shalom call can leave the runner.
const fs = require('node:fs')
const crypto = require('node:crypto')
const LOG = process.env.META_MOCK_LOG
const CTRL = process.env.META_MOCK_CONTROL
const original = globalThis.fetch
let counter = 0
const append = (o) => { if (LOG) fs.appendFileSync(LOG, JSON.stringify(o) + '\n') }
const loopback = (h) => h === '127.0.0.1' || h === 'localhost'

globalThis.fetch = async function patchedFetch(input, init) {
  const raw = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url
  const url = new URL(raw)
  if (loopback(url.hostname)) return original(input, init)
  if (url.hostname === 'graph.facebook.com') {
    let body = null
    try { body = JSON.parse(init && init.body) } catch { /* not JSON */ }
    let mode = 'ok'
    try { mode = JSON.parse(fs.readFileSync(CTRL, 'utf8')).mode } catch { /* default ok */ }
    const rec = { t: 'meta', method: (init && init.method) || 'GET', path: url.pathname, mode, body }
    const header = body && body.template && Array.isArray(body.template.components)
      ? body.template.components.find((c) => c.type === 'header') : null
    const link = header && header.parameters && header.parameters[0] && header.parameters[0].image && header.parameters[0].image.link
    if (link) {
      const res = await original(link)
      const buf = Buffer.from(await res.arrayBuffer())
      rec.header = {
        status: res.status, contentType: res.headers.get('content-type'), bytes: buf.length,
        sha256: crypto.createHash('sha256').update(buf).digest('hex'),
        loopback: loopback(new URL(link).hostname),
      }
    }
    append(rec)
    if (mode === 'timeout') throw new TypeError('fetch failed')
    if (mode === 'reject') {
      return new Response(JSON.stringify({ error: { message: '(#100) Invalid parameter', type: 'OAuthException', code: 100 } }),
        { status: 400, headers: { 'content-type': 'application/json' } })
    }
    counter += 1
    return new Response(JSON.stringify({ messaging_product: 'whatsapp', contacts: [{ input: 'x', wa_id: 'x' }],
      messages: [{ id: `wamid.QA.${Date.now()}.${counter}` }] }), { status: 200, headers: { 'content-type': 'application/json' } })
  }
  append({ t: 'blocked', host: url.hostname })
  throw new TypeError(`fetch failed: EXTERNAL_NETWORK_BLOCKED ${url.hostname}`)
}
