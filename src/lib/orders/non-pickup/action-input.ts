import type { NonPickupAction } from './management-transitions'

// F3-NR-02: strict boundary for a FUTURE, separately gated action endpoint.
// Pure validation only: no session, database reads/writes, payments or stock.
// Account, actor and role MUST be taken from the authenticated session on
// the server and revalidated in Postgres, never from this input.
const ACTIONS: readonly NonPickupAction[] = [
  'mark_offered', 'refer', 'start_return', 'confirm_return', 'resolve', 'reopen',
]
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const KEY = /^[a-zA-Z0-9_-]{8,100}$/
const EXACT_FIELDS = ['action', 'expected_version', 'request_key', 'reason', 'physical_receipt_id'] as const

export interface NonPickupActionInput {
  readonly action: NonPickupAction
  readonly expectedVersion: number
  readonly requestKey: string
  readonly reason: string
  readonly physicalReceiptId: string | null
}
export type ParsedNonPickupAction =
  | { readonly ok: true; readonly input: NonPickupActionInput }
  | { readonly ok: false; readonly reason: 'invalid_body' | 'invalid_action' | 'invalid_version' | 'invalid_key' | 'invalid_reason' | 'invalid_evidence' }

/** Not an authorization function. The caller must still enforce CSRF, RLS and account boundaries. */
export function parseNonPickupAction(raw: unknown): ParsedNonPickupAction {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return { ok: false, reason: 'invalid_body' }
  const body = raw as Record<string, unknown>
  if (Object.keys(body).some(k => !(EXACT_FIELDS as readonly string[]).includes(k))) {
    return { ok: false, reason: 'invalid_body' }
  }
  const action = body.action
  if (typeof action !== 'string' || !ACTIONS.some(a => a === action)) return { ok: false, reason: 'invalid_action' }
  const version = body.expected_version
  if (typeof version !== 'number' || !Number.isSafeInteger(version) || version < 1) {
    return { ok: false, reason: 'invalid_version' }
  }
  const key = body.request_key
  if (typeof key !== 'string' || !KEY.test(key)) return { ok: false, reason: 'invalid_key' }
  const reason = body.reason
  if (typeof reason !== 'string' || reason.trim().length < 1 || reason.trim().length > 500) {
    return { ok: false, reason: 'invalid_reason' }
  }
  const evidence = body.physical_receipt_id
  if (action === 'confirm_return') {
    if (typeof evidence !== 'string' || !ID.test(evidence)) return { ok: false, reason: 'invalid_evidence' }
  } else if (evidence !== undefined && evidence !== null) {
    return { ok: false, reason: 'invalid_evidence' }
  }
  return { ok: true, input: {
    action: action as NonPickupAction,
    expectedVersion: version,
    requestKey: key,
    reason: reason.trim(),
    physicalReceiptId: typeof evidence === 'string' ? evidence : null,
  } }
}
