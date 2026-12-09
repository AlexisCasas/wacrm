// D03: read and correct the decision about the advance. WACRM moves no money: 'yes' only states what is planned, 'no' authorises no
// retention and 'pending' keeps the case open. Revisions are append-only in the database.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { ADVANCE_FILTERS, type AdvanceDetail, type AdvanceFilter, type AdvanceRevision, type AdvanceRow } from './types'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const KEY = /^[A-Za-z0-9_-]{8,100}$/
const AMOUNT = /^\d{1,8}(\.\d{1,2})?$/
const PAGE = 25
const REFUSALS = ['no_advance_case', 'stale_version', 'no_confirmed_payment', 'exceeds_paid', 'below_refunded', 'refund_already_recorded']

type Admin = Pick<SupabaseClient, 'rpc' | 'from'>

const toRow = (r: Record<string, unknown>): AdvanceRow => ({
  ...(r as unknown as AdvanceRow),
  paid_confirmed: Number(r.paid_confirmed),
  refunded: Number(r.refunded),
  planned_amount: r.planned_amount === null || r.planned_amount === undefined ? null : Number(r.planned_amount),
})

async function list(ctx: AccountContext, admin: Admin, filter: AdvanceFilter, order: string | null, after: string | null): Promise<ServiceResult<AdvanceRow[]>> {
  const { data, error } = await admin.rpc('list_order_advances', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_filter: filter, p_order: order, p_after: after, p_limit: PAGE,
  })
  if (error) {
    if (error.code === '42501') return fail(403, error.message === 'feature_disabled' ? 'feature_disabled' : 'forbidden')
    if (error.code === 'PGRST202' || error.code === '42883') return fail(403, 'feature_disabled')
    console.error('[advances] list failed:', error.code)
    return fail(500, 'internal_error')
  }
  return { ok: true, status: 200, body: ((data ?? []) as Array<Record<string, unknown>>).map(toRow) }
}

export async function listAdvances(
  ctx: AccountContext, admin: Admin, filter: string | null, after: string | null,
): Promise<ServiceResult<{ items: AdvanceRow[]; next: string | null }>> {
  const chosen = (filter ?? 'open') as AdvanceFilter
  if (!ADVANCE_FILTERS.includes(chosen) || (after !== null && !UUID.test(after))) return fail(400, 'invalid_request')
  const result = await list(ctx, admin, chosen, null, after)
  if (!result.ok) return result
  const items = result.body.slice(0, PAGE)
  return { ok: true, status: 200, body: { items, next: result.body.length > PAGE ? items[items.length - 1].order_id : null } }
}

export async function readAdvance(ctx: AccountContext, admin: Admin, orderId: string): Promise<ServiceResult<AdvanceDetail>> {
  if (!UUID.test(orderId)) return fail(400, 'invalid_order_id')
  const result = await list(ctx, admin, 'all', orderId, null)
  if (!result.ok) return result
  if (!result.body[0]) return fail(404, 'not_found')
  // The history is read with the caller's own identity (RLS).
  const { data, error } = await ctx.supabase.from('order_advance_decisions')
    .select('version, decision, planned_amount, previous_decision, previous_amount, reason, support, actor_name, actor_area, created_at')
    .eq('account_id', ctx.accountId).eq('order_id', orderId).order('version', { ascending: false }).limit(100)
  if (error) return fail(500, 'internal_error')
  const history = ((data ?? []) as AdvanceRevision[]).map((h) => ({
    ...h,
    planned_amount: h.planned_amount === null ? null : Number(h.planned_amount),
    previous_amount: h.previous_amount === null ? null : Number(h.previous_amount),
  }))
  return { ok: true, status: 200, body: { advance: result.body[0], history } }
}

export async function recordAdvanceDecision(
  ctx: AccountContext, admin: Admin, orderId: string, input: Record<string, unknown>,
): Promise<ServiceResult<{ version: number; replayed: boolean }>> {
  const text = (value: unknown) => (typeof value === 'string' ? value.trim() : '')
  const decision = text(input.decision)
  const reason = text(input.reason)
  const support = text(input.support)
  const requestKey = text(input.request_key)
  const amount = text(input.planned_amount).replace(',', '.')
  const version = input.expected_version
  if (!UUID.test(orderId) || !KEY.test(requestKey) || !['yes', 'no', 'pending'].includes(decision) || !reason || reason.length > 500 ||
      support.length > 1000 || typeof version !== 'number' || !Number.isInteger(version) || version < 0 ||
      (decision === 'yes' ? !AMOUNT.test(amount) || Number(amount) <= 0 : amount !== '') ||
      (decision === 'no' && !support)) {
    return fail(400, 'invalid_request')
  }
  const { data, error } = await admin.rpc('record_order_advance_decision', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId, p_request_key: requestKey, p_expected_version: version,
    p_decision: decision, p_planned_amount: decision === 'yes' ? amount : null, p_reason: reason, p_support: support || null,
  })
  if (error) {
    if (error.code === '42501') return fail(403, error.message === 'feature_disabled' ? 'feature_disabled' : 'forbidden')
    if (error.code === '22023') return fail(409, 'request_conflict')
    console.error('[advances] decision failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = (data ?? {}) as Record<string, unknown>
  if (result.ok === false) return fail(409, REFUSALS.includes(String(result.reason)) ? String(result.reason) : 'request_conflict')
  if (result.ok !== true || typeof result.version !== 'number') return fail(500, 'internal_error')
  return { ok: true, status: 200, body: { version: result.version, replayed: result.replayed === true } }
}
