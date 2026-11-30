import { execFileSync } from 'node:child_process'
import { expect } from '@playwright/test'

export const BASE = 'http://appbase:3000' // production commit
export const CAND = 'http://app:3000' // PR #188
export const CUTOFF = '2026-11-29T05:00:00Z'
export const STATES = ['confirmed', 'processed', 'in_transit', 'at_destination', 'not_found', 'finalized']
export const FINANCIAL = ['balance', 'unpaid', 'partially_paid', 'paid']

export const sql = (q) => execFileSync('psql', [process.env.QA_DB_URL, '-v', 'ON_ERROR_STOP=1', '-Atc', q], { encoding: 'utf8' }).trim()
export const lines = (text) => text.split('\n').filter(Boolean)
export const note = (text) => console.log(`EVIDENCE ${text}`)

const sessions = []
export async function session(browser, origin, who) {
  const context = await browser.newContext()
  sessions.push(context)
  const page = await context.newPage()
  await page.goto(`${origin}/login`)
  await page.locator('#email').fill(`${who}@qa.example.invalid`)
  await page.locator('#password').fill(process.env.QA_PASSWORD)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'))
  await page.goto('about:blank') // no screen keeps polling or writing behind the API calls
  const request = context.request
  return {
    async get(path) {
      const res = await request.get(origin + path)
      return { status: res.status(), body: await res.json().catch(() => null) }
    },
    async post(path, data) {
      const res = await request.post(origin + path, { data })
      return { status: res.status(), body: await res.json().catch(() => null) }
    },
  }
}
export const pair = async (browser, who) => ({ base: await session(browser, BASE, who), cand: await session(browser, CAND, who) })

// Oracle: written from qa.expected (intent) and the raw columns, ordered like the endpoint promises.
export function oracle({ account = 'a', state, financial, q, status, cut = false } = {}) {
  const where = [`o.account_id = (select ${account} from qa.ids)`]
  if (state) where.push(`e.state = '${state}'`)
  if (financial) where.push(financial === 'balance' ? `e.financial in ('unpaid','partially_paid')` : `e.financial = '${financial}'`)
  if (q) where.push(`o.customer_name ilike '%${q}%'`)
  if (status) where.push(`o.delivery_status = '${status}'`)
  if (cut) where.push('e.visible')
  return lines(sql(`select o.id from qa.expected e join public.order_confirmations o on o.id = e.order_id where ${where.join(' and ')} order by o.confirmed_at desc, o.id desc`))
}

// Follows every cursor. Returns the ids in the order served and the number of pages.
export async function walk(client, params, limit = 50) {
  const ids = []
  const orders = []
  let cursor = null
  let pages = 0
  do {
    const query = new URLSearchParams({ ...params, limit: String(limit), ...(cursor ? { cursor } : {}) })
    const res = await client.get(`/api/orders/confirmed?${query}`)
    expect(res.status, `GET confirmed?${query}`).toBe(200)
    for (const o of res.body.orders) {
      ids.push(o.id)
      orders.push(o)
    }
    cursor = res.body.next_cursor
    expect(++pages).toBeLessThan(500)
  } while (cursor)
  expect(new Set(ids).size, 'no order twice').toBe(ids.length)
  return { ids, orders, pages }
}

export function combos() {
  const out = []
  for (const state of [undefined, ...STATES]) {
    for (const financial of [undefined, ...FINANCIAL]) {
      out.push(Object.fromEntries(Object.entries({ state, financial }).filter(([, v]) => v)))
    }
  }
  return out
}

const VOLATILE = /^(now|generated_at|server_time|signed_url|url|expires_at)$/
const normalize = (v) => (Array.isArray(v) ? v.map(normalize) : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).filter(([k]) => !VOLATILE.test(k)).map(([k, x]) => [k, normalize(x)])) : v)

// Logistics, payments, Shalom and history endpoints on old and new orders: base and candidate must answer the same.
export function operationalPaths() {
  const rows = lines(sql(`select distinct on (e.bucket, e.state) e.order_id || ' ' || o.conversation_id from qa.expected e join public.order_confirmations o on o.id = e.order_id
    where o.account_id = (select a from qa.ids) and e.bucket <> 'twin' order by e.bucket, e.state, e.customer`)).map((l) => l.split(' '))
  const ids = rows.map(([id]) => id)
  const paths = ['/api/orders/confirmed/access', '/api/orders/payments/with-balance', '/api/orders/shalom/abandoned', '/api/orders/logistics/orders/pending', '/api/orders/logistics/orders/pending?q=old']
  for (let i = 0; i < ids.length; i += 50) for (const kind of ['logistics', 'payments', 'shalom']) paths.push(`/api/orders/${kind}/summary?ids=${ids.slice(i, i + 50).join(',')}`)
  for (const [id, conversation] of rows) {
    paths.push(`/api/orders/payments/orders/${id}`, `/api/orders/shalom/orders/${id}`, `/api/orders/logistics/orders/${id}`, `/api/orders/logistics/documents?order_id=${id}`)
    paths.push(`/api/orders/payments/conversation?conversation_id=${conversation}`, `/api/orders/history?conversation_id=${conversation}`)
  }
  return paths
}

export async function sameAnswers(clients, who, requireOk) {
  const tally = {}
  for (const path of operationalPaths()) {
    const base = await clients.base.get(path)
    const cand = await clients.cand.get(path)
    expect(cand.status, `${who} ${path} status`).toBe(base.status)
    expect(normalize(cand.body), `${who} ${path} body`).toEqual(normalize(base.body))
    expect(base.status, `${who} ${path}`).toBeLessThan(500)
    expect(base.status, `${who} ${path} rate limited`).not.toBe(429)
    const family = path.split('?')[0].replace(/[0-9a-f]{8}-[0-9a-f-]{27}/g, ':id')
    tally[family] ??= {}
    tally[family][base.status] = (tally[family][base.status] ?? 0) + 1
  }
  note(`${who} operational endpoints identical base vs candidate: ${JSON.stringify(tally)}`)
  if (requireOk) for (const [family, statuses] of Object.entries(tally)) expect(statuses[200] ?? 0, `${family} never answered 200`).toBeGreaterThan(0)
}

export async function identicalLists(clients, who, account = 'a') {
  let compared = 0
  for (const params of [...combos(), { q: 'old' }, { status: 'held' }]) {
    const query = new URLSearchParams({ ...params, limit: '50' })
    const base = await clients.base.get(`/api/orders/confirmed?${query}`)
    const cand = await clients.cand.get(`/api/orders/confirmed?${query}`)
    expect(base.status, `${who} ${query}`).toBe(200)
    expect(cand, `${who} ${query}`).toEqual(base)
    compared++
  }
  const all = oracle({ account })
  expect((await walk(clients.cand, {}, 7)).ids).toEqual(all)
  note(`${who}: ${compared} filter combinations byte-equal base vs candidate; full walk = ${all.length} orders`)
}
