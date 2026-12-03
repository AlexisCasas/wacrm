// Test support only (real local stack). The IMMEDIATE arrival notice is stamped due with PostgreSQL's WALL clock (`next_attempt_at = now()` inside the
// trigger of 20261205000001), while the real-stack suites claim with a SIMULATED `p_now` anchored on a fixed calendar date. Once the real date passed that
// anchor, a fresh notice was "not due yet" for the suite and nothing was ever claimed. Production is unaffected (there p_now is the same wall clock).
// This re-stamps the freshly created, never attempted notice of ONE order onto the simulated clock, after checking that the stamp really is the wall clock:
// the results no longer depend on the day the suite runs, and a change of the database contract would still fail here.
import type { QaWorld } from '@/lib/orders/logistics/test-support/qa-env'

const WALL_CLOCK_TOLERANCE_MS = 15 * 60_000

export async function alignArrivalNotice(w: QaWorld, orderId: string, simulatedNow: string): Promise<void> {
  const { data, error } = await w.admin.from('order_shipment_messages').select('id, next_attempt_at').eq('order_id', orderId).eq('kind', 'destination_arrival_customer').eq('status', 'pending').eq('attempt', 0)
  if (error) throw error
  for (const row of (data ?? []) as Array<{ id: string; next_attempt_at: string }>) {
    const stamp = Date.parse(row.next_attempt_at)
    if (stamp === Date.parse(simulatedNow)) continue // already aligned
    if (Math.abs(stamp - Date.now()) > WALL_CLOCK_TOLERANCE_MS) throw new Error(`arrival notice due stamp is not the database wall clock: ${row.next_attempt_at}`)
    const u = await w.admin.from('order_shipment_messages').update({ next_attempt_at: simulatedNow }).eq('id', row.id)
    if (u.error) throw u.error
  }
}
