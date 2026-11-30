// With the cutoff active, a HIDDEN order is still operable: the same writes on twin orders through production and candidate code.
import { randomUUID } from 'node:crypto'
import { test, expect } from '@playwright/test'
import { pair, sql, note, walk } from './helpers.mjs'

test('payments, delivery and Shalom writes behave the same on a hidden order', async ({ browser }) => {
  const clients = await pair(browser, 'supervisor')
  const run = async (side, suffix, numero) => {
    const id = sql(`select order_id from qa.expected where customer = 'QA gemelo ${side}'`)
    const client = clients[side]
    const pay = await client.post(`/api/orders/payments/orders/${id}`, { action: 'register', request_key: randomUUID(), amount: '40', kind: 'advance', method: 'yape', operation_number: `QAOP${suffix}`, paid_at: '2026-11-20T15:00:00Z' })
    const confirm = await client.post(`/api/orders/payments/orders/${id}`, { action: 'confirm', payment_id: pay.body?.payment_id, expected_version: pay.body?.row_version })
    const shalom = await client.post(`/api/orders/shalom/orders/${id}`, { action: 'register', numero_orden: numero, codigo: 'AB12' })
    const delivered = await client.post(`/api/orders/payments/orders/${id}`, { action: 'mark_delivered', note: 'QA' })
    const state = sql(`select concat_ws('|',
      (select financial_status || ':' || paid_confirmed from public.order_financials where order_id = '${id}'),
      (select string_agg(status || ':' || amount, ',' order by amount) from public.order_payments where order_id = '${id}'),
      (select count(*) from public.order_shipments where order_id = '${id}'),
      (select count(*) from public.order_finalizations where order_id = '${id}'))`)
    const shape = (r) => `${r.status}${r.body?.error ? ':' + r.body.error : ''}`
    return { id, steps: [shape(pay), shape(confirm), shape(shalom), shape(delivered)], state }
  }
  const base = await run('base', 'B', '91000001')
  const cand = await run('cand', 'C', '91000002')
  note(`writes [register, confirm, shalom, mark_delivered] base ${JSON.stringify(base.steps)} state ${base.state}`)
  note(`writes [register, confirm, shalom, mark_delivered] cand ${JSON.stringify(cand.steps)} state ${cand.state}`)
  expect(cand.steps).toEqual(base.steps)
  expect(cand.state).toBe(base.state)
  expect(base.steps[0]).toBe('201')
  const listed = (await walk(clients.cand, {})).ids
  expect(listed).not.toContain(cand.id)
  expect(listed).not.toContain(base.id)
  note('both operated orders stay hidden from the list (confirmed_at is unchanged)')
})
