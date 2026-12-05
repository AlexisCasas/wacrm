import type { NonPickupManagementStatus } from './list-model'

// F3-NR-02: draft, PURE transition guard for the shared Logistics queue.
// No database, order/payment/shipment writes, messages, stock allocation or
// external actions. The eventual server RPC MUST enforce these conditions
// independently with session identity, RLS, version fencing and idempotency.
// Business authorization for any financial adjustment or resale is separate.
export type NonPickupOperatorArea = 'logistics' | 'supervisor'
export type NonPickupAction =
  | 'mark_offered'
  | 'refer'
  | 'start_return'
  | 'confirm_return'
  | 'resolve'
  | 'reopen'

export type NonPickupTransitionFailure =
  | 'invalid_state'
  | 'invalid_action'
  | 'reason_required'
  | 'physical_evidence_required'
  | 'logistics_verifier_required'
  | 'supervisor_required'
  | 'invalid_transition'

export type NonPickupTransitionResult =
  | { readonly ok: true; readonly to: NonPickupManagementStatus; readonly requiresEvent: true }
  | { readonly ok: false; readonly reason: NonPickupTransitionFailure }

export interface NonPickupTransitionRequest {
  readonly current: NonPickupManagementStatus | null
  readonly action: NonPickupAction
  readonly area: NonPickupOperatorArea
  readonly reason: string
  /** Server-validated identifier of an existing physical receipt. Never a client-controlled file URL. */
  readonly physicalReceiptId?: string | null
}

const STATES: readonly NonPickupManagementStatus[] = [
  'in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved',
]
const ACTIONS: readonly NonPickupAction[] = [
  'mark_offered', 'refer', 'start_return', 'confirm_return', 'resolve', 'reopen',
]
const RECEIPT = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i

/** Explicit, conservative state machine. No operation here changes a real order. */
export function evaluateNonPickupTransition(request: NonPickupTransitionRequest): NonPickupTransitionResult {
  const { current, action, area, reason } = request
  // Missing cases must be opened only by a separately authorized, idempotent create RPC.
  // A transition cannot create an invisible case or resolve an unknown order.
  if (current === null || !STATES.includes(current)) return { ok: false, reason: 'invalid_state' }
  if (!ACTIONS.includes(action) || !['logistics', 'supervisor'].includes(area)) {
    return { ok: false, reason: 'invalid_action' }
  }
  if (typeof reason !== 'string' || !reason.trim() || reason.trim().length > 500) {
    return { ok: false, reason: 'reason_required' }
  }
  if (action === 'reopen') {
    if (area !== 'supervisor') return { ok: false, reason: 'supervisor_required' }
    return current === 'resolved'
      ? { ok: true, to: 'in_review', requiresEvent: true }
      : { ok: false, reason: 'invalid_transition' }
  }
  // An already resolved case cannot silently be changed: Supervisor must
  // reopen it with a reason, leaving an append-only audit trail.
  if (current === 'resolved') return { ok: false, reason: 'invalid_transition' }
  if (action === 'confirm_return') {
    if (area !== 'logistics') return { ok: false, reason: 'logistics_verifier_required' }
    if (current !== 'in_return') return { ok: false, reason: 'invalid_transition' }
    if (!request.physicalReceiptId || !RECEIPT.test(request.physicalReceiptId)) {
      return { ok: false, reason: 'physical_evidence_required' }
    }
    return { ok: true, to: 'returned', requiresEvent: true }
  }
  if (current === 'returned' && action !== 'resolve') {
    return { ok: false, reason: 'invalid_transition' }
  }
  if (current === 'in_return' && action !== 'resolve') {
    return { ok: false, reason: 'invalid_transition' }
  }
  // A return still in transit cannot be closed as if its physical receipt
  // were finished; a separate exception workflow may be designed later.
  if (current === 'in_return' && action === 'resolve') {
    return { ok: false, reason: 'invalid_transition' }
  }
  const target: Record<Exclude<NonPickupAction, 'reopen' | 'confirm_return'>, NonPickupManagementStatus> = {
    mark_offered: 'offered',
    refer: 'referred',
    start_return: 'in_return',
    resolve: 'resolved',
  }
  const to = target[action]
  return to && current !== to
    ? { ok: true, to, requiresEvent: true }
    : { ok: false, reason: 'invalid_transition' }
}
