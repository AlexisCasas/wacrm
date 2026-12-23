// QA-ONLY preload for the disposable server. Simulates the WhatsApp Cloud API, records each payload and blocks every non-loopback host.
const fs = require('node:fs')
const LOG = process.env.META_MOCK_LOG
const CTRL = process.env.META_MOCK_CONTROL
const original = globalThis.fetch
let counter = 0
const append = (o) => fs.appendFileSync(LOG, JSON.stringify({ at: new Date().toISOString(), ...o }) + '\n')
const loopback = (h) => h === '127.0.0.1' || h === 'localhost'
const json = (body, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

globalThis.fetch = async function patchedFetch(input, init) {
  const url = new URL(typeof input === 'string' ? input : input instanceof URL ? input.href : input.url)
  if (loopback(url.hostname)) return original(input, init)
  if (url.hostname !== 'graph.facebook.com') {
    append({ t: 'blocked', host: url.hostname })
    throw new TypeError(`fetch failed: EXTERNAL_NETWORK_BLOCKED ${url.hostname}`)
  }
  let body = null
  try { body = JSON.parse(init && init.body) } catch { /* not JSON */ }
  let mode = 'ok'
  try { mode = JSON.parse(fs.readFileSync(CTRL, 'utf8')).mode } catch { /* default */ }
  const rec = { t: 'meta', method: (init && init.method) || 'GET', path: url.pathname, mode, body }
  const link = body && body.audio && body.audio.link
  if (link) {
    const res = await original(link)
    rec.audio = { status: res.status, contentType: res.headers.get('content-type'), bytes: (await res.arrayBuffer()).byteLength }
  }
  append(rec)
  if (mode === 'timeout') throw new TypeError('fetch failed')
  if (mode === 'reject') return json({ error: { message: '(#100) Invalid parameter', type: 'OAuthException', code: 100 } }, 400)
  if (mode === 'slow') await new Promise((r) => setTimeout(r, 25000))
  counter += 1
  return json({ messaging_product: 'whatsapp', contacts: [{ input: 'x', wa_id: 'x' }], messages: [{ id: `wamid.QA.${Date.now()}.${counter}` }] })
}
