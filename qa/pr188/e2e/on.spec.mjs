// Cutoff active for account A only.
import { test, expect } from '@playwright/test'
import { pair, sql, lines, note, oracle, walk, combos, identicalLists, sameAnswers, CUTOFF, STATES } from './helpers.mjs'

const at = (o) => Date.parse(o.confirmed_at)

test('exact boundary: one second (and one microsecond) before is hidden, the instant itself and later are listed', async ({ browser }) => {
  const { cand } = await pair(browser, 'supervisor')
  const { orders, ids } = await walk(cand, {}, 50)
  expect(ids).toEqual(oracle({ cut: true }))
  const shown = new Set(orders.map((o) => o.customer_name))
  for (const hidden of ['QA micro', 'QA ancient', 'QA old confirmed none', 'QA abandono viejo', 'QA gemelo cand']) expect(shown.has(hidden), hidden).toBe(false)
  for (const visible of ['QA edge confirmed none', 'QA d30 confirmed none', 'QA future finalized paid', 'QA abandono nuevo']) expect(shown.has(visible), visible).toBe(true)
  expect(orders.filter((o) => at(o) < Date.parse(CUTOFF))).toEqual([])
  expect(orders.filter((o) => at(o) === Date.parse(CUTOFF))).toHaveLength(24)
  note(`cutoff ${CUTOFF}: ${ids.length} listed, ${oracle().length - ids.length} hidden; 24 orders exactly on the instant listed; 04:59:59 and 04:59:59.999999 hidden`)
})

test('every state (real RPC) x collection filter, with paging at several page sizes', async ({ browser }) => {
  for (const who of ['supervisor', 'logistica']) {
    const { base, cand } = await pair(browser, who)
    const counts = []
    for (const params of combos()) {
      const want = oracle({ ...params, cut: true })
      expect(want.length, JSON.stringify(params)).toBeGreaterThan(0)
      for (const limit of [50, 3]) expect((await walk(cand, params, limit)).ids, `${who} ${JSON.stringify(params)} limit=${limit}`).toEqual(want)
      // candidate == what production returns, minus the orders before the cutoff
      const all = await walk(base, params, 50)
      expect(all.orders.filter((o) => at(o) >= Date.parse(CUTOFF)).map((o) => o.id)).toEqual(want)
      expect(all.ids.length).toBeGreaterThan(want.length)
      counts.push(`${params.state ?? '-'}/${params.financial ?? '-'}=${want.length}of${all.ids.length}`)
    }
    note(`${who} ${counts.length} state x collection combinations (listed of total): ${counts.join(' ')}`)
  }
})

test('page size 1 across the shared instant: no gaps, no repeats, no hidden order', async ({ browser }) => {
  const { cand } = await pair(browser, 'supervisor')
  for (const params of [{}, { state: 'confirmed' }, { state: 'in_transit', financial: 'balance' }]) {
    const walked = await walk(cand, params, 1)
    expect(walked.ids).toEqual(oracle({ ...params, cut: true }))
    note(`limit=1 ${JSON.stringify(params)}: ${walked.pages} pages, matches the oracle in order`)
  }
})

test('search and delivery status combined with state and collection', async ({ browser }) => {
  const { cand, base } = await pair(browser, 'supervisor')
  for (const q of ['edge', 'd30', 'future', 'abandono', 'QA']) {
    for (const params of [{}, { state: 'at_destination' }, { financial: 'balance' }, { status: 'held' }, { state: 'processed', financial: 'paid', status: 'acknowledged' }]) {
      const search = { ...params, q }
      const want = oracle({ ...params, q, cut: true })
      expect((await walk(cand, search, 5)).ids, JSON.stringify(search)).toEqual(want)
    }
  }
  const hidden = lines(sql(`select order_id from qa.expected where customer in ('QA old confirmed none', 'QA micro', 'QA ancient')`))
  expect(hidden).toHaveLength(3)
  for (const id of hidden) {
    for (const q of [id, id.slice(0, 8)]) {
      expect((await walk(base, { q })).ids, 'production finds it').toContain(id)
      expect((await walk(cand, { q })).ids).not.toContain(id)
      expect((await walk(cand, { q, state: STATES[0] })).ids).not.toContain(id)
    }
  }
  expect((await walk(cand, { q: 'old' })).ids).toEqual([])
  note('search by name, full order id and id prefix never returns an order before the cutoff')
})

test('the browser cannot move the cutoff; other roles stay refused', async ({ browser }) => {
  const { cand } = await pair(browser, 'supervisor')
  expect((await walk(cand, { visibleFrom: '2000-01-01', confirmed_orders_visible_from: '2000-01-01', account_id: sql('select b from qa.ids') })).ids).toEqual(oracle({ cut: true }))
  for (const who of ['comercial', 'viewer', 'sinarea', 'flagoff']) {
    const clients = await pair(browser, who)
    for (const path of ['/api/orders/confirmed', '/api/orders/confirmed?state=confirmed', '/api/orders/confirmed/access']) {
      const base = await clients.base.get(path)
      expect(await clients.cand.get(path), `${who} ${path}`).toEqual(base)
      if (!path.endsWith('access')) expect(base.status).toBe(403)
    }
    note(`${who}: same refusal on base and candidate`)
  }
})

test('another account does not receive the cutoff', async ({ browser }) => {
  const clients = await pair(browser, 'otracuenta')
  const mine = oracle({ account: 'b' })
  expect(mine).toHaveLength(2)
  expect((await walk(clients.cand, {})).ids).toEqual(mine)
  expect((await walk(clients.cand, { state: 'in_transit' })).ids).toEqual(oracle({ account: 'b', state: 'in_transit' }))
  for (const params of [{}, { state: 'in_transit' }, { financial: 'balance' }, { q: 'vieja' }]) {
    const query = new URLSearchParams(params)
    expect(await clients.cand.get(`/api/orders/confirmed?${query}`)).toEqual(await clients.base.get(`/api/orders/confirmed?${query}`))
  }
  note('account B: its order from 1 Nov is still listed (table and RPC), identical to production')
})

for (const who of ['supervisor', 'logistica']) {
  test(`logistics, payments and Shalom unchanged with the cutoff active (${who}), including hidden orders`, async ({ browser }) => {
    await sameAnswers(await pair(browser, who), who, true)
  })
}
for (const who of ['comercial', 'viewer']) {
  test(`logistics, payments and Shalom refusals unchanged (${who})`, async ({ browser }) => {
    await sameAnswers(await pair(browser, who), who, false)
  })
}
