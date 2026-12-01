import type { SupabaseClient } from '@supabase/supabase-js'

import { isOrderUiStatus, type OrderUiStatus } from '@/lib/orders/order-state'

// The state shown on each row of "Pedidos confirmados". It is NOT computed here: public.order_ui_states() applies the same expression as the "Estado"
// filter and the Inbox, with the CALLER's client. It only reads what WACRM already keeps; neither the carrier nor WhatsApp is called.

/** One entry per requested order; `null` when it could not be read (an unknown state is never reported as "confirmed"). */
export async function readListUiStatus(supabase: SupabaseClient, accountId: string, orderIds: string[]): Promise<Map<string, OrderUiStatus | null>> {
  const states = new Map<string, OrderUiStatus | null>(orderIds.map((id) => [id, null]))
  if (orderIds.length === 0) return states
  const { data, error } = await supabase.rpc('order_ui_states', { p_account_id: accountId, p_order_ids: orderIds })
  if (error) {
    console.error('[orders] list state read failed:', error.code)
    return states
  }
  for (const row of (data ?? []) as Array<{ order_id: string; ui_status: string }>) {
    if (states.has(row.order_id) && isOrderUiStatus(row.ui_status)) states.set(row.order_id, row.ui_status)
  }
  return states
}
