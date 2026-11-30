// Network probe with three outcomes: reached | blocked | inconclusive.
// "closed" passes only on a recognised "blocked" error; an unknown error, a refused TCP connection (something answered)
// or a broken probe is a FAILURE. "open" (preparation only) passes only if the same probes reach the internet.
import dns from 'node:dns/promises'
import net from 'node:net'
import os from 'node:os'

const mode = process.argv[2]
if (mode !== 'open' && mode !== 'closed') process.exit(2)

const NO_ROUTE = ['ENETUNREACH', 'EHOSTUNREACH', 'EADDRNOTAVAIL', 'EAFNOSUPPORT', 'ETIMEDOUT', 'TIMEOUT']
// c-ares reports "could not contact any server" as ECONNREFUSED or ETIMEOUT; no DNS answer was received.
const NO_DNS = ['ENOTFOUND', 'EAI_AGAIN', 'ESERVFAIL', 'ETIMEOUT', 'ECONNREFUSED', 'ENETUNREACH', 'EHOSTUNREACH', 'TIMEOUT']
const NO_HTTP = [...NO_ROUTE, 'ENOTFOUND', 'EAI_AGAIN', 'UND_ERR_CONNECT_TIMEOUT', 'TimeoutError']

const classify = (code, blockedCodes) => (blockedCodes.includes(code) ? 'blocked' : `inconclusive(${code})`)

const tcp = (host, port) => new Promise((resolve) => {
  const s = net.connect({ host, port })
  const end = (outcome) => { s.destroy(); resolve(outcome) }
  s.setTimeout(4000, () => end('blocked'))
  s.once('connect', () => end('reached'))
  s.once('error', (e) => end(e.code === 'ECONNREFUSED' ? 'reached' : classify(e.code, NO_ROUTE)))
})

const attempt = async (promise, blockedCodes) => {
  let timer
  try {
    await Promise.race([promise, new Promise((_, reject) => { timer = setTimeout(reject, 8000, { code: 'TIMEOUT' }) })])
    return 'reached'
  } catch (e) {
    // DOMException (timeout) carries a numeric .code: only string codes are meaningful, otherwise use the name.
    return classify([e?.cause?.code, e?.code, e?.name].find((c) => typeof c === 'string'), blockedCodes)
  } finally {
    clearTimeout(timer)
  }
}

const direct = new dns.Resolver({ timeout: 3000, tries: 1 })
direct.setServers(['8.8.8.8'])

const external = {
  'dns system resolver': () => attempt(dns.lookup('example.com'), NO_DNS),
  'dns udp 8.8.8.8': () => attempt(direct.resolve4('example.com'), NO_DNS),
  'tcp 1.1.1.1:443': () => tcp('1.1.1.1', 443),
  'tcp 8.8.8.8:53': () => tcp('8.8.8.8', 53),
  'https example.com': () => attempt(fetch('https://example.com', { signal: AbortSignal.timeout(5000) }), NO_HTTP),
}
const closedOnly = {
  'tcp ipv6 2606:4700:4700::1111': () => tcp('2606:4700:4700::1111', 443),
  'cloud metadata': () => tcp('169.254.169.254', 80),
  'host gateway listener 8999': () => tcp('172.31.250.1', 8999),
  'host gateway ssh': () => tcp('172.31.250.1', 22),
}

let failed = 0
const check = (ok, text) => { console.log(`${ok ? 'PASS' : 'FAIL'} ${mode} ${text}`); if (!ok) failed++ }

if (mode === 'closed') {
  // Positive controls inside the QA network: they prove that DNS and TCP work in THIS network namespace.
  check((await attempt(dns.lookup('db'), [])) === 'reached', 'control: resolves db')
  check((await tcp('db', 5432)) === 'reached', 'control: connects db:5432')
  const global6 = Object.values(os.networkInterfaces()).flat().filter((a) => a.family === 'IPv6' && !a.internal && !a.address.startsWith('fe80'))
  check(global6.length === 0, 'no routable IPv6 address')
}
const expected = mode === 'open' ? 'reached' : 'blocked'
for (const [name, run] of Object.entries(mode === 'open' ? external : { ...external, ...closedOnly })) {
  const outcome = await run()
  check(outcome === expected, `${name}: ${outcome}`)
}
process.exit(failed ? 1 : 0)
