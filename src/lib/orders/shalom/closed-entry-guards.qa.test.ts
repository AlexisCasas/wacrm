// @vitest-environment node
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { mkReadyOrder, setShipmentFlag } from './test-support/ready-order'
import { registerShipment, refreshShipment } from './service'
import { readShalomConfig } from './config'

let w: QaWorld
vi.setConfig({ testTimeout: 30000, hookTimeout: 120000 })
describe.skipIf(!QA_ENABLED)('SHALOM-LOAD-03B1 closure versus shipment registration (disposable real stack)', () => {
  beforeAll(async () => { w = await createWorld(); await setShipmentFlag(w, w.acc, true) })
  afterAll(async () => { if (w) await w.dispose() })
  const close = (order: string) => w.admin.rpc('close_order_administratively', { p_account: w.acc, p_actor: w.logi.id, p_order: order })
  const register = (order: string, number: string) => registerShipment(w.ctxOf(w.logi, w.acc), w.admin, order, { numero: number, codigo: 'QA12' })
  const shipment = async (order: string) => {
    const r = await w.admin.from('order_shipments').select('tracking_state,next_poll_at,claim_token,lease_until').eq('order_id', order).maybeSingle()
    expect(r.error).toBeNull()
    return r.data
  }
  it('refuses registration and manual refresh after closure without invoking the provider', async () => {
    const o = await mkReadyOrder(w, w.acc, 'closed-first')
    expect((await close(o)).data).toMatchObject({ ok: true, changed: true })
    expect(await register(o, '80000001')).toMatchObject({ ok: false, status: 409, error: 'stopped' })
    const fetchTracking = vi.fn(async () => ({ httpStatus: 404, body: null }))
    expect(await refreshShipment(w.ctxOf(w.logi, w.acc), w.admin, o, { provider: { name: 'fake', fetchTracking }, cfg: readShalomConfig({}) })).toMatchObject({ ok: false, status: 409, error: 'stopped' })
    expect(fetchTracking).not.toHaveBeenCalled()
    expect(await shipment(o)).toBeNull()
  })
  it('serializes independent HTTP requests to close and register; no active shipment survives', async () => {
    for (let i = 0; i < 4; i++) {
      const o = await mkReadyOrder(w, w.acc, 'closure-race-' + i)
      const [c, r] = await Promise.all([close(o), register(o, String(80000010 + i))])
      expect(c.error, JSON.stringify(c.error)).toBeNull()
      expect(c.data).toMatchObject({ ok: true, changed: true })
      if (!r.ok) expect(r).toMatchObject({ status: 409, error: 'stopped' })
      const s = await shipment(o)
      if (s) expect(s).toMatchObject({ tracking_state: 'stopped', next_poll_at: null, claim_token: null, lease_until: null })
    }
  })
})
