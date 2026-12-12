// @vitest-environment node
// Runs only against the disposable local Supabase stack; never calls Shalom.
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { acquireQaLock, releaseQaLock } from './test-support/qa-lock'
import { setShipmentFlag } from './test-support/ready-order'
import { at, shalomOps } from './test-support/shalom-ops'

vi.setConfig({ testTimeout: 30_000, hookTimeout: 570_000 })
let w: QaWorld

describe.skipIf(!QA_ENABLED)('SHALOM-FIX-C queue priority in PostgreSQL', () => {
  beforeAll(async () => {
    await acquireQaLock()
    w = await createWorld()
    await setShipmentFlag(w, w.acc, true)
  })
  afterAll(async () => {
    if (w) await w.dispose()
    releaseQaLock()
  })

  it('prefers due transit but an origin overdue by over two hours comes first', async () => {
    const ops = shalomOps(w)
    const origin = await ops.shipAt('priority-origin', 'at_origin')
    const transit = await ops.shipAt('priority-transit', 'in_transit')
    const schedule = async (order: string, time: string) => {
      const { error } = await w.admin.from('order_shipments').update({ next_poll_at: time }).eq('order_id', order)
      expect(error).toBeNull()
    }
    await schedule(origin.order, at(60))
    await schedule(transit.order, at(120))
    let rows = await ops.claim(at(121))
    expect(rows.map(r => r.order_id).slice(0, 2)).toEqual([transit.order, origin.order])
    let release = await w.admin.rpc('release_shipment_claims', { p_tokens: rows.map(r => r.claim_token), p_next_poll_at: null })
    expect(release.error).toBeNull()
    await schedule(origin.order, at(-1))
    rows = await ops.claim(at(121))
    expect(rows.map(r => r.order_id).slice(0, 2)).toEqual([origin.order, transit.order])
    release = await w.admin.rpc('release_shipment_claims', { p_tokens: rows.map(r => r.claim_token), p_next_poll_at: null })
    expect(release.error).toBeNull()
  })
})
