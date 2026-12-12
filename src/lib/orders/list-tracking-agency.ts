import type { SupabaseClient } from '@supabase/supabase-js'

import type { OrderTrackingAgency } from '@/lib/orders/confirmed-orders-types'

// The agency shown on each row of "Pedidos confirmados". ONE aggregated read of order_tracking_modes for the whole page (never per row), with
// the CALLER's client (RLS) and an explicit account filter. Read-only: it never changes the commercial agency or the tracking mode.

/**
 * One entry per requested order.
 * - no row, or tracking_mode='shalom'  -> `{ mode: 'shalom' }` (today's presentation: the commercial agency, unchanged)
 * - tracking_mode='manual'             -> `{ mode: 'manual', name }` (the effective logistics agency, e.g. Olva)
 * - lookup failed                      -> `null` for every order: the UI must show no agency rather than a possibly wrong one
 */
export async function readListTrackingAgency(
  supabase: SupabaseClient, accountId: string, orderIds: string[],
): Promise<Map<string, OrderTrackingAgency | null>> {
  const out = new Map<string, OrderTrackingAgency | null>()
  if (orderIds.length === 0) return out
  const { data, error } = await supabase.from('order_tracking_modes')
    .select('order_id, tracking_mode, manual_agency_name')
    .eq('account_id', accountId).in('order_id', orderIds)
  if (error) {
    console.error('[orders] list tracking agency read failed:', error.code)
    for (const id of orderIds) out.set(id, null)
    return out
  }
  for (const id of orderIds) out.set(id, { mode: 'shalom' })
  for (const r of (data ?? []) as Array<{ order_id: string; tracking_mode: string; manual_agency_name: string | null }>) {
    const name = typeof r.manual_agency_name === 'string' ? r.manual_agency_name.trim() : ''
    if (out.has(r.order_id) && r.tracking_mode === 'manual' && name) out.set(r.order_id, { mode: 'manual', name })
    // a manual row without a usable name cannot be shown as manual: treat it as unknown, never as Shalom
    else if (out.has(r.order_id) && r.tracking_mode === 'manual') out.set(r.order_id, null)
  }
  return out
}
