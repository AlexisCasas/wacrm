// F3-03B: read-only, caller-RLS-scoped triage for an existing AUD-12 request.
// Historical payment flags are NOT current financial reconciliation.
// No write RPC, approval, refund, stock, Shalom or WhatsApp side effects.
import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { assessLateCancellationReview, type LateCancellationTriage } from './review-safety'
import { LATE_SITUATIONS, type LateSituation } from './types'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const isSituation = (value: unknown): value is LateSituation =>
  typeof value === 'string' && (LATE_SITUATIONS as readonly string[]).includes(value)

export interface LateReviewPreview {
  readonly request_id: string
  readonly order_id: string
  readonly situation_at_request: LateSituation
  readonly current_situation: LateSituation | null
  readonly facts_currently_verified: false
  readonly historical_payment_flags: {
    readonly has_confirmed_payment: boolean | null
    readonly has_unconfirmed_payment: boolean | null
  }
  readonly review: LateCancellationTriage
}

export async function previewLateCancellationReview(
  ctx: AccountContext, requestId: string,
): Promise<ServiceResult<LateReviewPreview>> {
  if (!UUID.test(requestId)) return fail(400, 'invalid_request_id')
  // Caller RLS controls request visibility. Never fetch using service_role.
  const { data: request, error: requestError } = await ctx.supabase
    .from('late_cancellation_requests')
    .select('id,order_id,situation,facts')
    .eq('account_id', ctx.accountId).eq('id', requestId).maybeSingle()
  if (requestError) return fail(500, 'internal_error')
  if (!request) return fail(404, 'not_found')
  if (!UUID.test(request.order_id) || !isSituation(request.situation)) return fail(500, 'invalid_request_record')
  const historical = request.facts
  const facts = historical && typeof historical === 'object' && !Array.isArray(historical)
    ? historical as Record<string, unknown> : {}
  const flag = (value: unknown) => typeof value === 'boolean' ? value : null

  const [order, shipment, logistics, cancelled, manual] = await Promise.all([
    ctx.supabase.from('order_confirmations').select('id')
      .eq('account_id', ctx.accountId).eq('id', request.order_id).maybeSingle(),
    ctx.supabase.from('order_shipments').select('logistic_status,tracking_state,pickup_state')
      .eq('account_id', ctx.accountId).eq('order_id', request.order_id).maybeSingle(),
    ctx.supabase.from('order_logistics').select('status')
      .eq('account_id', ctx.accountId).eq('order_id', request.order_id).maybeSingle(),
    ctx.supabase.from('order_cancellations').select('order_id')
      .eq('account_id', ctx.accountId).eq('order_id', request.order_id).maybeSingle(),
    ctx.supabase.from('order_manual_deliveries').select('order_id')
      .eq('account_id', ctx.accountId).eq('order_id', request.order_id).maybeSingle(),
  ])
  if (order.error || shipment.error || logistics.error || cancelled.error || manual.error)
    return fail(500, 'internal_error')
  // Order that is no longer visible must not leak its current state.
  if (!order.data) return fail(404, 'not_found')

  const state = shipment.data
  const status = state?.logistic_status
  const delivered = Boolean(cancelled.data || manual.data ||
    status === 'delivered' || state?.tracking_state === 'delivered' ||
    state?.pickup_state === 'picked_up')
  const current: LateSituation | null = delivered ? null
    : state ? status === 'at_destination' ? 'at_destination' : 'in_transit'
    : logistics.data?.status === 'ready_for_dispatch' ? 'packed'
    : logistics.data?.status === 'packing' || logistics.data?.status === 'voucher_validated'
      ? 'voucher' : null

  // No approved current finance/physical source is integrated. Unknown stays
  // unknown; these historical hints can never permit approval.
  const review = assessLateCancellationReview({
    situation_at_request: request.situation,
    current_situation: current,
    has_confirmed_payment: null,
    has_unconfirmed_payment: null,
    financial_status: null,
    physical_receipt_verified: false,
    original_order_is_closed: delivered,
  })
  return { ok: true, status: 200, body: {
    request_id: request.id,
    order_id: request.order_id,
    situation_at_request: request.situation,
    current_situation: current,
    facts_currently_verified: false,
    historical_payment_flags: {
      has_confirmed_payment: flag(facts.has_confirmed_payment),
      has_unconfirmed_payment: flag(facts.has_unconfirmed_payment),
    },
    review,
  } }
}
