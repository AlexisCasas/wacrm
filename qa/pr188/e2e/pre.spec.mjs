// New code on the old schema: documents why the migration must go first.
import { test, expect } from '@playwright/test'
import { pair, sql, note, oracle, walk } from './helpers.mjs'

test('before the migration: production code works, candidate code fails on every endpoint that uses the shared resolver', async ({ browser }) => {
  expect(sql(`select count(*) from information_schema.columns where table_name = 'order_integration_settings' and column_name = 'confirmed_orders_visible_from'`)).toBe('0')
  const { base, cand } = await pair(browser, 'supervisor')
  expect((await walk(base, {})).ids).toEqual(oracle())
  const [order] = oracle()
  for (const path of ['/api/orders/confirmed', '/api/orders/confirmed/access', `/api/orders/logistics/orders/${order}`, `/api/orders/payments/orders/${order}`, `/api/orders/shalom/orders/${order}`]) {
    const b = await base.get(path)
    const c = await cand.get(path)
    note(`pre-migration ${path.replace(order, ':id')}: base ${b.status}, candidate ${c.status}`)
    expect(b.status).toBe(200)
    expect(c.status).toBe(500)
  }
})
