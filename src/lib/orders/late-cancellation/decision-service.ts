// F3-03B · evaluation notes and approve / reject records of a late-cancellation request.
// History is read with the CALLER's client (row-level security). The facts and the two writes are service_role functions that take the account
// and the actor from the session and check everything again. Nothing here cancels, refunds, retains, ships or messages.
import type { SupabaseClient } from '@supabase/supabase-js'

import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

import { LATE_DECISIONS, type LateDecisionEntry, type LateDecisionView, type LateNoteEntry, type LateOrderFacts } from './decision-types'
import { parseLateReviewNote } from './review-note-input'

type Admin = Pick<SupabaseClient, 'rpc'>
const KEY = /^[A-Za-z0-9_-]{8,100}$/
const REFUSALS: Record<string, number> = {
  stale_version: 409, case_closed: 409, order_cancelled: 409, order_closed: 409, advance_decision_required: 409, advance_module_required: 409,
}
const RAISED: Record<string, [number, string]> = {
  feature_disabled: [403, 'decisions_disabled'], approver_required: [403, 'approver_required'], forbidden: [403, 'forbidden'],
  invalid_request: [400, 'invalid_request'], request_key_conflict: [409, 'request_key_conflict'],
}

const raised = (what: string, error: { code?: string; message?: string }) => {
  const known = (error.code === '42501' || error.code === '22023') ? RAISED[error.message ?? ''] : undefined
  if (known) return fail(known[0], known[1])
  console.error(`[late-cancellation] ${what} failed:`, error.code)
  return fail(500, 'internal_error')
}

export async function getLateDecisionView(ctx: AccountContext, admin: Admin, requestId: string): Promise<ServiceResult<LateDecisionView>> {
  if (!isUuid(requestId)) return fail(400, 'invalid_request_id')
  const { data, error } = await admin.rpc('get_late_cancellation_review', { p_account: ctx.accountId, p_actor: ctx.userId, p_request: requestId })
  if (error) return raised('review', error)
  const review = data as { ok: boolean; facts: LateOrderFacts; case_open: boolean; decisions_enabled: boolean; approver: boolean }
  if (!review.ok) return fail(404, 'not_found')
  const [decisions, notes] = await Promise.all([
    ctx.supabase.from('late_cancellation_decisions').select('version, decision, reason, evidence, actor_name, actor_role, created_at')
      .eq('account_id', ctx.accountId).eq('request_id', requestId).order('version', { ascending: false }).limit(50),
    ctx.supabase.from('late_cancellation_review_notes').select('id, note_kind, note, actor_name, created_at')
      .eq('account_id', ctx.accountId).eq('request_id', requestId).order('created_at', { ascending: false }).limit(50),
  ])
  if (decisions.error || notes.error) {
    console.error('[late-cancellation] history failed:', decisions.error?.code ?? notes.error?.code)
    return fail(500, 'internal_error')
  }
  const facts = review.facts
  return { ok: true, status: 200, body: {
    request_id: requestId,
    facts: {
      ...facts,
      paid_confirmed: Number(facts.paid_confirmed),
      refunded: Number(facts.refunded),
      advance_planned_amount: facts.advance_planned_amount === null ? null : Number(facts.advance_planned_amount),
    },
    case_open: review.case_open,
    blocked: !review.decisions_enabled ? 'decisions_disabled' : !review.approver ? 'approver_required' : !review.case_open ? 'case_closed' : null,
    decisions: (decisions.data ?? []) as LateDecisionEntry[],
    notes: (notes.data ?? []) as LateNoteEntry[],
  } }
}

export async function recordLateNote(ctx: AccountContext, admin: Admin, requestId: string, body: unknown): Promise<ServiceResult<{ replayed: boolean }>> {
  if (!isUuid(requestId)) return fail(400, 'invalid_request_id')
  const parsed = parseLateReviewNote(body)
  if (!parsed.ok) return fail(400, parsed.reason)
  const { data, error } = await admin.rpc('record_late_cancellation_review_note', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_request: requestId,
    p_request_key: parsed.value.requestKey, p_kind: parsed.value.noteKind, p_note: parsed.value.note,
  })
  if (error) return raised('note', error)
  const result = data as { replayed: boolean }
  return { ok: true, status: result.replayed ? 200 : 201, body: { replayed: result.replayed } }
}

export async function recordLateDecision(
  ctx: AccountContext, admin: Admin, requestId: string, body: Record<string, unknown>,
): Promise<ServiceResult<{ version: number; replayed: boolean }>> {
  if (!isUuid(requestId)) return fail(400, 'invalid_request_id')
  const text = (v: unknown, max: number) => (typeof v === 'string' && v.trim().length >= 1 && v.trim().length <= max ? v.trim() : null)
  const reason = text(body.reason, 500)
  const evidence = text(body.evidence, 1000)
  const version = body.expected_version
  if (
    Object.keys(body).some((k) => !['decision', 'reason', 'evidence', 'expected_version', 'request_key'].includes(k)) ||
    !(LATE_DECISIONS as readonly unknown[]).includes(body.decision) || !reason || !evidence ||
    typeof version !== 'number' || !Number.isInteger(version) || version < 0 ||
    typeof body.request_key !== 'string' || !KEY.test(body.request_key)
  ) return fail(400, 'invalid_request')
  const { data, error } = await admin.rpc('record_late_cancellation_decision', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_request: requestId, p_request_key: body.request_key,
    p_expected_version: version, p_decision: body.decision, p_reason: reason, p_evidence: evidence,
  })
  if (error) return raised('decision', error)
  const result = data as { ok: boolean; reason?: string; version: number; replayed: boolean }
  if (!result.ok) return fail(REFUSALS[result.reason ?? ''] ?? 500, result.reason ?? 'internal_error')
  return { ok: true, status: result.replayed ? 200 : 201, body: { version: result.version, replayed: result.replayed } }
}
