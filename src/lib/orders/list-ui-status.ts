import type { SupabaseClient } from '@supabase/supabase-js'

import { deriveOrderUiStatus, type OrderUiStatus } from '@/lib/orders/order-state'

// The state shown on each row of "Pedidos confirmados". Same inputs and same precedence as public.order_ui_status() (the function behind the "Estado"
// filter), read with the CALLER's client so row-level security applies exactly as it does to the filter. It only reads the rows WACRM already keeps
// (order_logistics, order_shipments): the carrier is never called from here.

type LogisticsRow = { order_id: string; status: string | null }
type ShipmentRow = {
  order_id: string
  logistic_status: string | null
  tracking_state: string | null
  last_error_kind: string | null
  last_error_code: string | null
}

/** One entry per requested order; `null` for all of them when either read fails (an unknown state is never reported as "confirmed"). */
export async function readListUiStatus(supabase: SupabaseClient, accountId: string, orderIds: string[]): Promise<Map<string, OrderUiStatus | null>> {
  if (orderIds.length === 0) return new Map()
  const [logistics, shipments] = await Promise.all([
    supabase.from('order_logistics').select('order_id, status').eq('account_id', accountId).in('order_id', orderIds),
    supabase.from('order_shipments').select('order_id, logistic_status, tracking_state, last_error_kind, last_error_code').eq('account_id', accountId).in('order_id', orderIds),
  ])
  if (logistics.error || shipments.error) {
    console.error('[orders] list state read failed:', logistics.error?.code ?? shipments.error?.code)
    return new Map(orderIds.map((id) => [id, null]))
  }
  const byLogistics = new Map(((logistics.data ?? []) as LogisticsRow[]).map((r) => [r.order_id, r]))
  const byShipment = new Map(((shipments.data ?? []) as ShipmentRow[]).map((r) => [r.order_id, r]))
  return new Map(
    orderIds.map((id) => {
      const shipment = byShipment.get(id)
      return [
        id,
        deriveOrderUiStatus({
          logisticsStatus: byLogistics.get(id)?.status,
          shipmentLogisticStatus: shipment?.logistic_status,
          shipmentTrackingState: shipment?.tracking_state,
          shipmentErrorKind: shipment?.last_error_kind,
          shipmentErrorCode: shipment?.last_error_code,
        }),
      ]
    }),
  )
}
