import type { SupabaseClient } from '@supabase/supabase-js'
import type { ClaimedShipment } from './poller'

// Provisional policy from SHALOM-LOAD-02: accelerate only after 8 consecutive applied
// not_found answers spanning >=12h. The current answer is the eighth; the previous seven
// must belong to the same account, order, identifier and failure epoch. The existing
// attentionWindowHours fallback is deliberately unchanged by this incremental policy.
export const NOT_FOUND_EARLY_HOURS = 12
export const NOT_FOUND_EARLY_COUNT = 8
const WINDOW_MS = NOT_FOUND_EARLY_HOURS * 3_600_000
type Evidence = { outcome: string; finished_at: string }

export function provesNotFoundStreak(rows: Evidence[], now: Date): boolean {
  if (rows.length !== NOT_FOUND_EARLY_COUNT - 1 || rows.some(r => r.outcome !== 'not_found')) return false
  const times = rows.map(r => Date.parse(r.finished_at))
  const at = now.getTime()
  if (!Number.isFinite(at) || times.some(t => !Number.isFinite(t) || t > at)) return false
  return at - Math.min(...times) >= WINDOW_MS
}

export async function earlyNotFoundAttention(admin: SupabaseClient, row: ClaimedShipment, started: Date, finished: Date): Promise<boolean> {
  if (!row.first_failure_at || row.consecutive_failures < NOT_FOUND_EARLY_COUNT - 1) return false
  const first = Date.parse(row.first_failure_at)
  if (!Number.isFinite(first) || finished.getTime() - first < WINDOW_MS) return false

  // Never scan on a healthy shipment or a first failure. Bound the read to seven rows,
  // and do not filter by outcome: a technical failure between 404s must break the streak.
  // Exclude ignored/late responses and pre-refresh/pre-replacement history.
  try {
    const { data, error } = await admin.from('order_shipment_polls')
      .select('outcome,finished_at')
      .eq('account_id', row.account_id)
      .eq('order_id', row.order_id)
      .eq('identifier_version', row.identifier_version)
      .eq('applied', true)
      .gte('finished_at', row.first_failure_at)
      .lt('started_at', started.toISOString())
      .order('started_at', { ascending: false })
      .order('id', { ascending: false })
      .limit(NOT_FOUND_EARLY_COUNT - 1)
    if (error || !Array.isArray(data)) return false
    return provesNotFoundStreak(data, finished)
  } catch {
    // Missing evidence must never accelerate suspension. Continue with the legacy policy.
    return false
  }
}
