// User-facing order state ("Estado") and Cobranza status shared by "Pedidos confirmados" and the Inbox.
//
// The database is the single source of truth: public.order_ui_status() (migration 20261206000001) computes the state and every filter / chip reads
// it through the read-model RPCs. `deriveOrderUiStatus` below is the SAME precedence written in TypeScript; it exists for display fallbacks and so the
// mapping is covered by unit tests (order-state.test.ts also asserts the SQL function keeps the same branches). Never reimplement the mapping elsewhere.
//
// Delivery states of the InkaClick integration (held, pending, sending, sent, acknowledged, failed, dead) are NOT part of this state.

export const ORDER_STATES = ['confirmed', 'processed', 'in_transit', 'at_destination', 'not_found', 'finalized'] as const
export type OrderUiStatus = (typeof ORDER_STATES)[number]

/** Cobranza filter values (the semantics of the existing Pedidos confirmados filter: `balance` = unpaid or partially paid). */
export const FINANCIAL_FILTERS = ['balance', 'unpaid', 'partially_paid', 'paid'] as const
export type FinancialFilter = (typeof FINANCIAL_FILTERS)[number]
export type FinancialStatus = 'unpaid' | 'partially_paid' | 'paid'

export function isOrderUiStatus(value: unknown): value is OrderUiStatus {
  return typeof value === 'string' && (ORDER_STATES as readonly string[]).includes(value)
}

export function isFinancialFilter(value: unknown): value is FinancialFilter {
  return typeof value === 'string' && (FINANCIAL_FILTERS as readonly string[]).includes(value)
}

export function isFinancialStatus(value: unknown): value is FinancialStatus {
  return value === 'unpaid' || value === 'partially_paid' || value === 'paid'
}

export interface OrderStateInput {
  /** order_logistics.status, or null when the order has no logistics row. */
  logisticsStatus?: string | null
  /** order_shipments.logistic_status */
  shipmentLogisticStatus?: string | null
  /** order_shipments.tracking_state */
  shipmentTrackingState?: string | null
  shipmentErrorKind?: string | null
  shipmentErrorCode?: string | null
  /** The customer voucher template was sent for the CURRENT validated voucher (public.order_voucher_notice_sent). */
  voucherNoticeSent?: boolean | null
}

const NOT_FOUND_CODES = ['not_found', 'order_not_available']
const PROCESSED_LOGISTICS = ['voucher_validated', 'packing', 'ready_for_dispatch']

/** Same precedence as public.order_ui_status(): finalized > not_found > at_destination > in_transit > processed > confirmed. */
export function deriveOrderUiStatus(input: OrderStateInput): OrderUiStatus {
  const { logisticsStatus, shipmentLogisticStatus, shipmentTrackingState, shipmentErrorKind, shipmentErrorCode, voucherNoticeSent } = input
  if (shipmentLogisticStatus === 'delivered' || shipmentTrackingState === 'delivered') return 'finalized'
  if (
    shipmentTrackingState === 'requires_attention' &&
    shipmentErrorKind === 'order' &&
    shipmentErrorCode != null &&
    NOT_FOUND_CODES.includes(shipmentErrorCode)
  ) {
    return 'not_found'
  }
  if (shipmentLogisticStatus === 'at_destination') return 'at_destination'
  if (shipmentLogisticStatus === 'in_transit') return 'in_transit'
  // through logistics: voucher validated (or later) AND its template sent; the carrier's "at origin" is processed on its own
  if (shipmentLogisticStatus === 'at_origin' || (voucherNoticeSent === true && logisticsStatus != null && PROCESSED_LOGISTICS.includes(logisticsStatus))) return 'processed'
  return 'confirmed'
}

/**
 * Representative order of a conversation with several confirmed orders (mirrors inbox_conversation_order_states): orders that are not finalized
 * come first, then the most recent `confirmedAt`, then the highest id. Returns the chosen item, or null for an empty list.
 */
export function pickRepresentativeOrder<T extends { id: string; confirmedAt: string; status: OrderUiStatus }>(orders: readonly T[]): T | null {
  let best: T | null = null
  for (const order of orders) {
    if (best === null) {
      best = order
      continue
    }
    const a = [order.status === 'finalized' ? 1 : 0, order.confirmedAt, order.id] as const
    const b = [best.status === 'finalized' ? 1 : 0, best.confirmedAt, best.id] as const
    if (a[0] !== b[0] ? a[0] < b[0] : a[1] !== b[1] ? a[1] > b[1] : a[2] > b[2]) best = order
  }
  return best
}

/** Tailwind classes per state: readable in light and dark, distinguishable from each other and from the Cobranza chips. */
export const ORDER_STATE_TONE: Record<OrderUiStatus, string> = {
  confirmed: 'bg-slate-500/15 text-slate-700 dark:text-slate-300',
  processed: 'bg-violet-500/15 text-violet-700 dark:text-violet-300',
  in_transit: 'bg-sky-500/15 text-sky-700 dark:text-sky-300',
  at_destination: 'bg-teal-500/15 text-teal-700 dark:text-teal-300',
  not_found: 'bg-red-500/15 text-red-700 dark:text-red-300',
  finalized: 'bg-emerald-500/15 text-emerald-700 dark:text-emerald-300',
}

export const FINANCIAL_TONE: Record<FinancialStatus, string> = {
  unpaid: 'bg-amber-500/15 text-amber-700 dark:text-amber-300',
  partially_paid: 'bg-orange-500/15 text-orange-700 dark:text-orange-300',
  paid: 'bg-lime-500/15 text-lime-700 dark:text-lime-300',
}
