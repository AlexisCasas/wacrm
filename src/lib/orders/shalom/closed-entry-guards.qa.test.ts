// @vitest-environment node
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { mkReadyOrder, setShipmentFlag } from './test-support/ready-order'
import { registerShipment, refreshShipment } from './service'
import { readShalomConfig } from './config'
import { pollClaimed, type ClaimedShipment } from './poller'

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
  it('records machine code and queue delay, but ignores a response arriving after closure', async () => {
    const o = await mkReadyOrder(w, w.acc, 'response-in-flight')
    expect(await register(o, '80000020')).toMatchObject({ ok: true })
    const now = new Date(Date.now() + 180000)
    const due = new Date(now.getTime() - 120000).toISOString()
    const u = await w.admin.from('order_shipments').update({ next_poll_at: due }).eq('order_id', o)
    expect(u.error).toBeNull()
    const claimed = await w.admin.rpc('claim_shipment_polls', { p_limit: 1, p_order: o, p_lease_seconds: 300, p_now: now.toISOString() })
    expect(claimed.error).toBeNull()
    expect(claimed.data).toHaveLength(1)
    const row = claimed.data[0] as ClaimedShipment
    expect(row.next_poll_at && Date.parse(row.next_poll_at)).toBe(Date.parse(due))
    let finish!: (response: { httpStatus: number; body: unknown }) => void
    const response = new Promise<{ httpStatus: number; body: unknown }>(resolve => { finish = resolve })
    const fetchTracking = vi.fn(() => response)
    const pending = pollClaimed(w.admin, row, { provider: { name: 'fake', fetchTracking }, cfg: readShalomConfig({ SHALOM_CONFIG_JSON: JSON.stringify({ timeoutMs: 10000 }) }), now: () => now }, 'cron')
    expect(fetchTracking).toHaveBeenCalledTimes(1)
    try {
      expect((await close(o)).data).toMatchObject({ ok: true, changed: true })
    } finally {
      finish({ httpStatus: 404, body: { error: { code: 'not_found', message: 'SYNTHETIC-PRIVATE-TEXT' } } })
    }
    expect(await pending).toMatchObject({ outcome: 'not_found', applied: false, ignoredReason: 'not_active' })
    expect(await shipment(o)).toMatchObject({ tracking_state: 'stopped', next_poll_at: null, claim_token: null, lease_until: null })
    const logs = await w.admin.from('order_shipment_polls').select('outcome,error_code,provider_code,queue_delay_ms,applied,ignored_reason').eq('order_id', o)
    expect(logs.error).toBeNull()
    expect(logs.data).toEqual([{ outcome: 'not_found', error_code: 'not_found', provider_code: 'not_found', queue_delay_ms: 120000, applied: false, ignored_reason: 'not_active' }])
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
