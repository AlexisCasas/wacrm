// F3-03B steps 5 and 6: execute an APPROVED late cancellation and open the return of its parcel.
// The execution is irreversible and who may run it has not been defined, so the account switch `execution_enabled` is off everywhere and no
// screen or route writes it. The database reuses the production cancellation and checks everything again. Nothing is refunded or sent.
import type { SupabaseClient } from '@supabase/supabase-js'

import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

type Admin = Pick<SupabaseClient, 'rpc'>
const KEY = /^[A-Za-z0-9_-]{8,100}$/

export interface ExecutionView {
  executed: { at: string; actor_name: string; reason: string } | null
  cancelled: boolean
  /** Why it cannot be executed now; empty means it can, for a named approver. */
  blockers: string[]
}

/** The request, as the CALLER may see it: unknown and foreign ids are the same answer. */
async function ownRequest(ctx: AccountContext, requestId: string): Promise<{ orderId: string; refused?: never } | { refused: ServiceResult<never> }> {
  if (!isUuid(requestId)) return { refused: fail(400, 'invalid_request_id') }
  const { data, error } = await ctx.supabase.from('late_cancellation_requests').select('order_id')
    .eq('account_id', ctx.accountId).eq('id', requestId).maybeSingle()
  if (error) {
    console.error('[late-cancellation] request lookup failed:', error.code)
    return { refused: fail(500, 'internal_error') }
  }
  if (!data) return { refused: fail(404, 'not_found') }
  return { orderId: (data as { order_id: string }).order_id }
}

export async function getExecutionView(ctx: AccountContext, admin: Admin, requestId: string): Promise<ServiceResult<ExecutionView>> {
  const request = await ownRequest(ctx, requestId)
  if (request.refused) return request.refused
  const [executed, cancelled, blockers] = await Promise.all([
    ctx.supabase.from('late_cancellation_executions').select('created_at, actor_name, reason')
      .eq('account_id', ctx.accountId).eq('request_id', requestId).maybeSingle(),
    ctx.supabase.from('order_cancellations').select('id').eq('account_id', ctx.accountId).eq('order_id', request.orderId).maybeSingle(),
    admin.rpc('late_cancellation_execution_blockers', { p_account: ctx.accountId, p_request: requestId }),
  ])
  const error = executed.error ?? cancelled.error ?? blockers.error
  if (error) {
    console.error('[late-cancellation] execution view failed:', error.code)
    return fail(500, 'internal_error')
  }
  const row = executed.data as { created_at: string; actor_name: string; reason: string } | null
  return { ok: true, status: 200, body: {
    executed: row ? { at: row.created_at, actor_name: row.actor_name, reason: row.reason } : null,
    cancelled: Boolean(cancelled.data),
    blockers: (blockers.data ?? []) as string[],
  } }
}

const RAISED: Record<string, [number, string]> = {
  feature_disabled: [403, 'execution_disabled'], approver_required: [403, 'approver_required'], forbidden: [403, 'forbidden'],
  invalid_request: [400, 'invalid_request'], request_key_conflict: [409, 'request_key_conflict'],
}

export async function executeLateCancellation(
  ctx: AccountContext, admin: Admin, requestId: string, body: Record<string, unknown>,
): Promise<ServiceResult<{ replayed: boolean }>> {
  const reason = typeof body.reason === 'string' ? body.reason.trim() : ''
  const version = body.expected_version
  if (
    Object.keys(body).some((k) => !['reason', 'expected_version', 'request_key', 'acknowledge_paid'].includes(k)) ||
    !reason || reason.length > 300 || typeof version !== 'number' || !Number.isInteger(version) || version < 1 ||
    typeof body.request_key !== 'string' || !KEY.test(body.request_key)
  ) return fail(400, 'invalid_request')
  const request = await ownRequest(ctx, requestId)
  if (request.refused) return request.refused
  const { data, error } = await admin.rpc('execute_late_cancellation', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_request: requestId, p_request_key: body.request_key,
    p_expected_version: version, p_reason: reason, p_ack_paid: body.acknowledge_paid === true,
  })
  if (error) {
    const known = error.code === '42501' || error.code === '22023' ? RAISED[error.message ?? ''] : undefined
    if (known) return fail(known[0], known[1])
    console.error('[late-cancellation] execution failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = data as { ok: boolean; reason?: string; replayed: boolean }
  if (!result.ok) return fail(409, result.reason ?? 'refused')
  return { ok: true, status: result.replayed ? 200 : 201, body: { replayed: result.replayed } }
}

/** The parcel of an order cancelled late enters the existing return flow (tray of non-pickups: evidence, verification, hold). */
export async function openCancellationReturn(
  ctx: AccountContext, admin: Admin, requestId: string, body: Record<string, unknown>,
): Promise<ServiceResult<{ case_id: string; created: boolean }>> {
  const reason = typeof body.reason === 'string' ? body.reason.trim() : ''
  if (Object.keys(body).some((k) => k !== 'reason') || !reason || reason.length > 500) return fail(400, 'invalid_request')
  const request = await ownRequest(ctx, requestId)
  if (request.refused) return request.refused
  const { data, error } = await admin.rpc('open_cancellation_return_case', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: request.orderId, p_reason: reason,
  })
  if (error) {
    if (error.code === '42501') return fail(403, error.message === 'feature_disabled' ? 'returns_disabled' : 'forbidden')
    console.error('[late-cancellation] return failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = data as { ok: boolean; reason?: string; case_id: string; created: boolean }
  if (!result.ok) return fail(409, result.reason ?? 'refused')
  return { ok: true, status: result.created ? 201 : 200, body: { case_id: result.case_id, created: result.created } }
}
