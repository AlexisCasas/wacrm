// D04: verify a returned product, hold it for one buyer and prepare a sale proposal. Nothing here sells, charges, creates an order or
// moves stock; every rule lives in the database functions and the browser cannot widen it.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { refuseNonPickup } from '@/lib/orders/non-pickup/gate'
import { EXPENSE_CONCEPTS, type CaseLedger, type LinkableOrder, type RecoveredUnitRow, type RecoveredUnitsPage, type ViewerArea } from './types'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const KEY = /^[A-Za-z0-9_-]{8,100}$/
const AMOUNT = /^\d{1,8}(\.\d{1,2})?$/
const PAGE = 25
const REFUSALS = ['unit_required', 'invalid_unit', 'return_not_confirmed', 'stale_version', 'unit_reserved', 'already_reserved', 'not_reserved', 'invalid_new_order', 'blocked']
const FORBIDDEN = ['logistics_verifier_required', 'logistics_or_supervisor_required']

type Admin = Pick<SupabaseClient, 'rpc' | 'from'>

async function refuse(ctx: AccountContext, admin: Admin) {
  const refused = await refuseNonPickup(ctx, admin)
  if (refused) return refused
  const { data, error } = await admin.from('non_pickup_unit_settings').select('enabled').eq('account_id', ctx.accountId).maybeSingle()
  return error || (data as { enabled?: boolean } | null)?.enabled !== true ? fail(403, 'feature_disabled') : null
}

export async function listRecoveredUnits(ctx: AccountContext, admin: Admin, after: string | null): Promise<ServiceResult<RecoveredUnitsPage>> {
  if (after !== null && !UUID.test(after)) return fail(400, 'invalid_request')
  const refused = await refuse(ctx, admin)
  if (refused) return refused
  const [{ data, error }, area] = await Promise.all([
    admin.rpc('list_non_pickup_units', { p_account: ctx.accountId, p_actor: ctx.userId, p_after: after, p_limit: PAGE }),
    ctx.supabase.rpc('advance_my_area', { p_account: ctx.accountId }),
  ])
  if (error || !Array.isArray(data) || area.error) {
    console.error('[recovered-units] listing unavailable:', error?.code ?? area.error?.code ?? 'invalid_rpc_result')
    return fail(500, 'internal_error')
  }
  const rows = (data as RecoveredUnitRow[]).map((r) => ({ ...r, original_price: Number(r.original_price) }))
  // pages are of parcels: every piece of a parcel travels together
  const parcels = [...new Set(rows.map((r) => r.case_id))]
  const shown = new Set(parcels.slice(0, PAGE))
  return { ok: true, status: 200, body: {
    items: rows.filter((r) => shown.has(r.case_id)), next: parcels.length > PAGE ? parcels[PAGE - 1] : null, viewer_area: area.data as ViewerArea,
  } }
}

/** Orders already created by the usual commercial flow that a proposal may point to. Name search, never the cancelled ones. */
export async function findLinkableOrders(ctx: AccountContext, admin: Admin, query: string | null): Promise<ServiceResult<{ orders: LinkableOrder[] }>> {
  const text = (query ?? '').trim()
  if (text.length < 3 || text.length > 80) return fail(400, 'invalid_request')
  const refused = await refuse(ctx, admin)
  if (refused) return refused
  const { data, error } = await admin.from('order_confirmations').select('id, customer_name, product, price')
    .eq('account_id', ctx.accountId).ilike('customer_name', `%${text.replace(/[\\%_]/g, '\\$&')}%`)
    .order('created_at', { ascending: false }).limit(20)
  if (error) return fail(500, 'internal_error')
  const found = (data ?? []) as LinkableOrder[]
  if (found.length === 0) return { ok: true, status: 200, body: { orders: [] } }
  const cancelled = await admin.from('order_cancellations').select('order_id').eq('account_id', ctx.accountId).in('order_id', found.map((o) => o.id))
  if (cancelled.error) return fail(500, 'internal_error')
  const gone = new Set(((cancelled.data ?? []) as Array<{ order_id: string }>).map((c) => c.order_id))
  return { ok: true, status: 200, body: { orders: found.filter((o) => !gone.has(o.id)).map((o) => ({ ...o, price: Number(o.price) })) } }
}

export async function applyRecoveredUnitAction(
  ctx: AccountContext, admin: Admin, input: Record<string, unknown>,
): Promise<ServiceResult<{ status: string; row_version: number; replayed: boolean }>> {
  const text = (value: unknown) => (typeof value === 'string' ? value.trim() : '')
  const action = text(input.action)
  const requestKey = text(input.request_key)
  const reason = text(input.reason)
  const version = input.expected_version
  const target = text(action === 'verify' ? input.case_id : input.unit_id)
  if (!KEY.test(requestKey) || !UUID.test(target) || !reason || reason.length > 500 ||
      typeof version !== 'number' || !Number.isInteger(version) || version < 0) {
    return fail(400, 'invalid_request')
  }
  const base = { p_account: ctx.accountId, p_actor: ctx.userId, p_request_key: requestKey, p_expected_version: version }
  let call: [string, Record<string, unknown>]
  if (action === 'verify') {
    if (typeof input.product_matches !== 'boolean' || !['intact', 'damaged', 'incomplete'].includes(text(input.condition))) return fail(400, 'invalid_request')
    const piece = [input.line_number, input.item_index]
    const named = piece.some((v) => v !== undefined)
    if (named && !piece.every((v) => typeof v === 'number' && Number.isInteger(v) && v >= 1 && v <= 10000)) return fail(400, 'invalid_request')
    call = ['verify_non_pickup_unit', {
      ...base, p_case: target, p_product_matches: input.product_matches, p_condition: text(input.condition), p_reason: reason,
      ...(named ? { p_line: input.line_number, p_item: input.item_index } : {}),
    }]
  } else if (action === 'reserve') {
    const heldFor = text(input.held_for)
    const hours = input.hours
    if (!heldFor || heldFor.length > 120 || typeof hours !== 'number' || !Number.isInteger(hours) || hours < 1 || hours > 168) return fail(400, 'invalid_request')
    call = ['set_non_pickup_unit_reservation', { ...base, p_unit: target, p_action: 'reserve', p_reason: reason, p_held_for: heldFor, p_hours: hours }]
  } else if (action === 'release') {
    call = ['set_non_pickup_unit_reservation', { ...base, p_unit: target, p_action: 'release', p_reason: reason }]
  } else if (action === 'propose') {
    const price = text(input.negotiated_price).replace(',', '.')
    const raw = Array.isArray(input.expenses) ? input.expenses : null
    const newOrder = text(input.new_order_id)
    if (!AMOUNT.test(price) || Number(price) <= 0 || !raw || raw.length > 20 || (newOrder && !UUID.test(newOrder))) return fail(400, 'invalid_request')
    const expenses: Array<{ concept: string; amount: number }> = []
    for (const entry of raw) {
      const item = (entry ?? {}) as Record<string, unknown>
      const concept = text(item.concept)
      const amount = text(item.amount).replace(',', '.')
      if (!concept || concept.length > 80 || !AMOUNT.test(amount) || Number(amount) <= 0) return fail(400, 'invalid_request')
      expenses.push({ concept, amount: Number(amount) })
    }
    call = ['save_non_pickup_resale_proposal', { ...base, p_unit: target, p_negotiated_price: price, p_expenses: expenses, p_new_order: newOrder || null, p_note: reason }]
  } else {
    // there is deliberately no "sell" action
    return fail(400, 'invalid_action')
  }
  const refused = await refuse(ctx, admin)
  if (refused) return refused

  const { data, error } = await admin.rpc(call[0], call[1])
  if (error) {
    if (error.code === '42501') return fail(403, 'forbidden')
    if (error.code === '22023') return fail(409, 'request_conflict')
    console.error('[recovered-units] action failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = (data ?? {}) as Record<string, unknown>
  if (result.ok === false) {
    const code = String(result.reason)
    if (FORBIDDEN.includes(code)) return fail(403, code)
    return fail(409, REFUSALS.includes(code) ? code : 'request_conflict', Array.isArray(result.blockers) ? { blockers: result.blockers } : undefined)
  }
  if (result.ok !== true || typeof result.status !== 'string' || typeof result.row_version !== 'number') return fail(500, 'internal_error')
  return { ok: true, status: 200, body: { status: result.status, row_version: result.row_version, replayed: result.replayed === true } }
}

export async function getCaseLedger(ctx: AccountContext, admin: Admin, caseId: string | null): Promise<ServiceResult<CaseLedger>> {
  if (!caseId || !UUID.test(caseId)) return fail(400, 'invalid_request')
  const refused = await refuse(ctx, admin)
  if (refused) return refused
  const { data, error } = await admin.rpc('get_non_pickup_case_ledger', { p_account: ctx.accountId, p_actor: ctx.userId, p_case: caseId })
  if (error) {
    if (error.code === '42501') return fail(403, 'forbidden')
    console.error('[recovered-units] ledger unavailable:', error.code)
    return fail(500, 'internal_error')
  }
  const { ok, ...ledger } = data as CaseLedger & { ok: boolean }
  if (!ok) return fail(404, 'not_found')
  return { ok: true, status: 200, body: {
    ...ledger,
    paid_confirmed: Number(ledger.paid_confirmed),
    refunded: Number(ledger.refunded),
    expenses_total: Number(ledger.expenses_total),
    expenses: ledger.expenses.map((e) => ({ ...e, amount: Number(e.amount) })),
  } }
}

export const CASE_RECORD_ACTIONS = ['customer_returned', 'customer_dismissed', 'expense', 'void_expense'] as const
const RECORD_REFUSALS = ['already_recorded', 'nothing_to_dismiss', 'duplicate_expense']
const DATE = /^\d{4}-\d{2}-\d{2}$/

/** Facts about a returned case: the original customer came back (or not), and expenses that happened. Nothing is charged to anyone. */
export async function applyCaseRecord(ctx: AccountContext, admin: Admin, input: Record<string, unknown>): Promise<ServiceResult<{ replayed: boolean }>> {
  const text = (value: unknown) => (typeof value === 'string' ? value.trim() : '')
  const action = text(input.action)
  const reason = text(input.reason)
  const requestKey = text(input.request_key)
  const base = { p_account: ctx.accountId, p_actor: ctx.userId }
  let call: [string, Record<string, unknown>]
  if (action === 'customer_returned' || action === 'customer_dismissed') {
    const caseId = text(input.case_id)
    if (!UUID.test(caseId) || !KEY.test(requestKey) || !reason || reason.length > 500) return fail(400, 'invalid_request')
    call = ['record_non_pickup_customer_return', { ...base, p_case: caseId, p_request_key: requestKey, p_kind: action === 'customer_returned' ? 'reappeared' : 'dismissed', p_note: reason }]
  } else if (action === 'expense') {
    const caseId = text(input.case_id)
    const amount = text(input.amount).replace(',', '.')
    const concept = text(input.concept)
    const spentOn = text(input.spent_on)
    const reference = text(input.reference)
    if (!UUID.test(caseId) || !KEY.test(requestKey) || !(EXPENSE_CONCEPTS as readonly string[]).includes(concept) ||
        !AMOUNT.test(amount) || Number(amount) <= 0 || !DATE.test(spentOn) || !reference || reference.length > 200) return fail(400, 'invalid_request')
    call = ['record_non_pickup_expense', { ...base, p_case: caseId, p_request_key: requestKey, p_concept: concept, p_amount: amount, p_spent_on: spentOn, p_reference: reference }]
  } else if (action === 'void_expense') {
    const expense = text(input.expense_id)
    if (!UUID.test(expense) || !reason || reason.length > 500) return fail(400, 'invalid_request')
    call = ['void_non_pickup_expense', { ...base, p_expense: expense, p_reason: reason }]
  } else {
    return fail(400, 'invalid_action')
  }
  const refused = await refuse(ctx, admin)
  if (refused) return refused
  const { data, error } = await admin.rpc(call[0], call[1])
  if (error) {
    if (error.code === '42501') return fail(403, 'forbidden')
    // 22007 / 22008: a date that does not exist
    if (error.code === '22023' || error.code === '22007' || error.code === '22008') return fail(409, 'request_conflict')
    console.error('[recovered-units] record failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = (data ?? {}) as Record<string, unknown>
  if (result.ok === false) {
    const code = String(result.reason)
    if (code === 'supervisor_required') return fail(403, code)
    return fail(409, RECORD_REFUSALS.includes(code) ? code : 'request_conflict')
  }
  if (result.ok !== true) return fail(500, 'internal_error')
  return { ok: true, status: 200, body: { replayed: result.replayed === true } }
}
