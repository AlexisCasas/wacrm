// CI-ONLY preload for the isolated QA server (never part of the image or production).
// Simulates ONLY the Gemini generateContent endpoint used by the existing Shalom voucher OCR provider, with a controllable answer,
// and records what was asked (never the API key, never the image bytes). Every other host goes to the previous patched fetch (meta-mock),
// which blocks anything that is not loopback or the simulated WhatsApp API.
const fs = require('node:fs')
const LOG = process.env.GEMINI_MOCK_LOG
const CTRL = process.env.GEMINI_MOCK_CONTROL
const previous = globalThis.fetch
const append = (o) => { if (LOG) fs.appendFileSync(LOG, JSON.stringify(o) + '\n') }
const FIELDS = ['customer_name', 'dni', 'phone', 'amount', 'shalom_number', 'shalom_code', 'destination']
const DEFAULT = {
  customer_name: ['Persona Sintetica', 0.9], dni: ['87654321', 0.95], phone: ['51900000001', 0.9], amount: ['10.00', 0.9],
  shalom_number: ['700123456', 0.97], shalom_code: ['AB12', 0.92], destination: ['AREQUIPA', 0.9],
}
const json = (status, body) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

globalThis.fetch = async function patchedFetch(input, init) {
  const raw = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url
  const url = new URL(raw)
  if (url.hostname !== 'generativelanguage.googleapis.com') return previous(input, init)
  let ctrl = { mode: 'ok' }
  try { ctrl = JSON.parse(fs.readFileSync(CTRL, 'utf8')) } catch { /* default ok */ }
  let body = {}
  try { body = JSON.parse(init && init.body) } catch { /* not JSON */ }
  const part = body.contents && body.contents[0] && body.contents[0].parts && body.contents[0].parts[0] && body.contents[0].parts[0].inline_data
  const headers = (init && init.headers) || {}
  append({ t: 'gemini', mode: ctrl.mode, path: url.pathname, method: (init && init.method) || 'GET', has_key: Boolean(headers['x-goog-api-key']), mime: part && part.mime_type, base64_chars: part && part.data ? part.data.length : 0 })
  if (ctrl.mode === 'http500') return json(500, { error: { message: 'internal secret detail', status: 'INTERNAL' } })
  if (ctrl.mode === 'http429') return json(429, { error: { message: 'quota', status: 'RESOURCE_EXHAUSTED' } })
  if (ctrl.mode === 'invalid') return json(200, { candidates: [{ finishReason: 'STOP', content: { parts: [{ text: 'this is not json' }] } }] })
  if (ctrl.mode === 'truncated') return json(200, { candidates: [{ finishReason: 'MAX_TOKENS', content: { parts: [{ text: '{"fields":' }] } }] })
  if (ctrl.mode === 'hang') {
    await new Promise((_resolve, reject) => {
      const signal = init && init.signal
      if (signal) signal.addEventListener('abort', () => reject(Object.assign(new Error('aborted'), { name: 'AbortError' })), { once: true })
    })
  }
  const fields = {}
  for (const name of FIELDS) {
    const override = ctrl.fields && ctrl.fields[name]
    const [value, confidence] = override ? [override.value, override.confidence] : DEFAULT[name]
    fields[name] = { value, confidence }
  }
  return json(200, { candidates: [{ finishReason: 'STOP', content: { parts: [{ text: JSON.stringify({ fields, doubtful_fields: ctrl.doubtful || [] }) }] } }], usageMetadata: { promptTokenCount: 1, candidatesTokenCount: 1 } })
}
