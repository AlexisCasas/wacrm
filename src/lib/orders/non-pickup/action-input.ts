// Strict body of a management action. confirm_return is NOT accepted here: it needs the evidence file (return-service).
// Account, actor and role come from the session and are re-validated in Postgres, never from this input.
export type NonPickupJsonAction = 'mark_offered' | 'refer' | 'start_return' | 'resolve' | 'reopen'

const ACTIONS: readonly NonPickupJsonAction[] = ['mark_offered', 'refer', 'start_return', 'resolve', 'reopen']
const ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const KEY = /^[a-zA-Z0-9_-]{8,100}$/
const EXACT_FIELDS = ['action', 'expected_version', 'request_key', 'reason', 'assignee_user_id']

export interface NonPickupActionInput {
  readonly action: NonPickupJsonAction
  readonly expectedVersion: number
  readonly requestKey: string
  readonly reason: string
  readonly assigneeUserId: string | null
}
export type ParsedNonPickupAction =
  | { readonly ok: true; readonly input: NonPickupActionInput }
  | { readonly ok: false; readonly reason: 'invalid_body' | 'invalid_action' | 'invalid_version' | 'invalid_key' | 'invalid_reason' | 'invalid_assignee' }

export function parseNonPickupAction(raw: unknown): ParsedNonPickupAction {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) return { ok: false, reason: 'invalid_body' }
  const body = raw as Record<string, unknown>
  if (Object.keys(body).some(k => !EXACT_FIELDS.includes(k))) return { ok: false, reason: 'invalid_body' }
  const action = body.action
  if (typeof action !== 'string' || !ACTIONS.some(a => a === action)) return { ok: false, reason: 'invalid_action' }
  const version = body.expected_version
  if (typeof version !== 'number' || !Number.isSafeInteger(version) || version < 1) return { ok: false, reason: 'invalid_version' }
  const key = body.request_key
  if (typeof key !== 'string' || !KEY.test(key)) return { ok: false, reason: 'invalid_key' }
  const reason = body.reason
  if (typeof reason !== 'string' || reason.trim().length < 1 || reason.trim().length > 500) return { ok: false, reason: 'invalid_reason' }
  const assignee = body.assignee_user_id
  if (action === 'refer') {
    if (typeof assignee !== 'string' || !ID.test(assignee)) return { ok: false, reason: 'invalid_assignee' }
  } else if (assignee !== undefined && assignee !== null) {
    return { ok: false, reason: 'invalid_assignee' }
  }
  return { ok: true, input: {
    action: action as NonPickupJsonAction, expectedVersion: version, requestKey: key, reason: reason.trim(),
    assigneeUserId: typeof assignee === 'string' ? assignee : null,
  } }
}
