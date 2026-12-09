// F3-NR-02: isolated, feature-gated server action boundary.
// Relies on apply_non_pickup_case_action (migration 20270101000000).
// Never touches orders, shipments, payments, templates, stock or messages.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { parseNonPickupAction } from './action-input'
import { refuseNonPickup } from './gate'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
type ActionResult = { ok: boolean; changed?: boolean; replayed?: boolean; reason?: string; status?: string; row_version?: number; case_id?: string }

export async function applyNonPickupAction(
  ctx: AccountContext,
  admin: Pick<SupabaseClient, 'from' | 'rpc'>,
  caseId: string,
  raw: unknown,
): Promise<ServiceResult<ActionResult>> {
  if (!UUID.test(caseId)) return fail(400, 'invalid_case_id')
  const parsed = parseNonPickupAction(raw)
  if (!parsed.ok) return fail(400, parsed.reason)
  const refused = await refuseNonPickup(ctx, admin)
  if (refused) return refused

  const { data, error } = await admin.rpc('apply_non_pickup_case_action', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_case: caseId,
    p_request_key: parsed.input.requestKey,
    p_expected_version: parsed.input.expectedVersion,
    p_action: parsed.input.action,
    p_reason: parsed.input.reason,
    p_assignee: parsed.input.assigneeUserId,
  })
  if (error) {
    if (error.code === '42501') return fail(403, 'forbidden')
    if (error.code === '22023') return fail(409, 'request_conflict')
    // D03: the case stays open while the advance has no decision.
    if (error.code === 'P0001' && error.message === 'advance_decision_pending') return fail(409, 'advance_decision_pending')
    console.error('[non-pickup] action RPC failed:', error.code)
    return fail(500, 'internal_error')
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) return fail(500, 'internal_error')
  const response = data as Record<string, unknown>
  if (response.ok === false) {
    if (typeof response.reason === 'string' && ['stale_version', 'invalid_transition', 'invalid_assignee', 'newer_open_episode'].includes(response.reason)) {
      return fail(409, response.reason)
    }
    if (response.reason === 'supervisor_required') return fail(403, 'supervisor_required')
    return fail(403, 'forbidden')
  }
  if (response.ok !== true || typeof response.case_id !== 'string' ||
      response.case_id.toLowerCase() !== caseId.toLowerCase() ||
      !Number.isSafeInteger(response.row_version) ||
      typeof response.changed !== 'boolean' || typeof response.replayed !== 'boolean') {
    return fail(500, 'internal_error')
  }
  return { ok: true, status: 200, body: {
    ok: true, case_id: caseId,
    changed: response.changed, replayed: response.replayed,
    row_version: response.row_version as number,
    ...(typeof response.status === 'string' ? { status: response.status } : {}),
  } }
}
