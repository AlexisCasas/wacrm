// QA double for the application process: no request may leave the runner. graph.facebook.com is answered locally and recorded; the mode file
// ("ok" | "fail") decides whether the "send" succeeds. Anything else that is not loopback gets a 503 and is recorded as blocked.
const fs = require('node:fs')
const path = require('node:path')

const OUT = path.join(process.cwd(), 'qa-browser-out')
fs.mkdirSync(OUT, { recursive: true })
const record = (entry) => fs.appendFileSync(path.join(OUT, 'outbound-calls.jsonl'), JSON.stringify(entry) + '\n')
const real = globalThis.fetch
let sent = 0

globalThis.fetch = async (input, init) => {
  const url = new URL(typeof input === 'string' || input instanceof URL ? String(input) : input.url)
  if (['127.0.0.1', 'localhost', '[::1]'].includes(url.hostname)) return real(input, init)
  if (url.hostname === 'graph.facebook.com' && url.pathname.endsWith('/messages')) {
    let mode = 'ok'
    try {
      mode = fs.readFileSync(path.join(process.cwd(), 'qa-graph-mode'), 'utf8').trim()
    } catch {}
    record({ kind: 'send', mode, body: JSON.parse(String(init?.body ?? '{}')) })
    if (mode === 'fail') return new Response(JSON.stringify({ error: { message: '(QA double) template rejected', code: 131000 } }), { status: 400 })
    return new Response(JSON.stringify({ messaging_product: 'whatsapp', messages: [{ id: `wamid.QA-${++sent}` }] }), { status: 200 })
  }
  record({ kind: 'blocked', host: url.hostname })
  return new Response('{}', { status: 503 })
}
