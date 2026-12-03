// @vitest-environment node
// Diagnostic on the UNMODIFIED base commit (temporary QA branch, never merged): shows why the arrival notices were never claimed by the real-stack suites.
import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'

import { createWorld, QA_ENABLED, type QaWorld } from '@/lib/orders/logistics/test-support/qa-env'
import { acquireQaLock, releaseQaLock } from '@/lib/orders/shalom/test-support/qa-lock'
import { setShipmentFlag } from '@/lib/orders/shalom/test-support/ready-order'
import { at, shalomOps } from '@/lib/orders/shalom/test-support/shalom-ops'

let w: QaWorld
vi.setConfig({ testTimeout: 60_000, hookTimeout: 570_000 })

describe.skipIf(!QA_ENABLED)('clock diagnostic', () => {
  beforeAll(async () => {
    await acquireQaLock()
    w = await createWorld()
    await setShipmentFlag(w, w.acc, true)
    const s = await w.admin.from('order_shipment_settings').update({ destination_customer_message_enabled: true, arrival_message_template_name: 'qa_diag', arrival_message_template_language: 'es', arrival_message_template_params: ['customer_name'] }).eq('account_id', w.acc)
    if (s.error) throw s.error
  }, 570_000)
  afterAll(async () => {
    if (w) await w.dispose()
    releaseQaLock()
  }, 90_000)

  it('next_attempt_at is the database wall clock, p_now is the simulated clock: claimed 0 with the simulated one, 1 with the wall clock', async () => {
    const o = shalomOps(w)
    const { order } = await o.shipAt('diag', 'at_destination', { destinationAt: '2026-12-01T14:00:00Z' })
    const { data } = await w.admin.from('order_shipment_messages').select('next_attempt_at, status, attempt').eq('order_id', order).single()
    const row = data as { next_attempt_at: string; status: string; attempt: number }
    const claim = async (now: string) => ((await w.admin.rpc('claim_shipment_messages', { p_limit: 5, p_lease_seconds: 60, p_max_attempts: 3, p_order: order, p_now: now })).data ?? []) as unknown[]
    const simulated = await claim(at(0))
    const wall = new Date(Date.now() + 1000).toISOString()
    const real = await claim(wall)
    console.info('CLOCK_DIAGNOSTIC', JSON.stringify({ next_attempt_at: row.next_attempt_at, simulated_p_now: at(0), wall_clock_p_now: wall, claimed_with_simulated: simulated.length, claimed_with_wall_clock: real.length }))
    expect(Date.parse(row.next_attempt_at)).toBeGreaterThan(Date.parse(at(0)))
    expect(Math.abs(Date.parse(row.next_attempt_at) - Date.now())).toBeLessThan(15 * 60_000)
    expect(simulated).toHaveLength(0)
    expect(real).toHaveLength(1)
  })
})
