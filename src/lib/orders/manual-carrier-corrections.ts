import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { REQUEST_KEY_PATTERN } from '@/lib/orders/logistics/constants'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

// OLVA-FIX-02. Correction of human errors in manual (non-Shalom) tracking: withdraw a receipt,
// restart packaging. Nothing is deleted: the database writes immutable audit rows and flips a
// state. The caller's session is the only source of account, actor and role.

export const CORRECTION_REASON_MAX = 500

/** A reason the database will accept: 1..500 chars after trim, no control characters. */
export function normalizeCorrectionReason(value: unknown): string | null {
  if (typeof value !== 'string') return null
  const reason = value.trim()
  if (reason.length === 0 || reason.length > CORRECTION_REASON_MAX) return null
  if (/[\u0000-\u001f\u007f-\u009f]/u.test(reason)) return null
  return reason
}

type RpcOutcome = {
  ok?: boolean; changed?: boolean; status?: string; reason?: string
  withdrawal_id?: string; restart_id?: string; was_sent?: boolean; had_sent_message?: boolean
}

function mapRpcFailure(error: { code?: string }): ServiceResult<never> {
  if (error.code === '42501') return fail(403, 'not_authorized')
  console.error('[manual-corrections] rpc failed:', error.code)
  return fail(500, 'internal_error')
}

export async function withdrawManualCarrierDocument(
  ctx: LogisticsCaller, admin: SupabaseClient,
  input: { orderId: string; documentId: string; requestKey: unknown; reason: unknown; acknowledgeSent: boolean },
): Promise<ServiceResult<{ status: 'withdrawn'; changed: boolean; was_sent: boolean }>> {
  if (!isUuid(input.orderId) || !isUuid(input.documentId)) return fail(400, 'invalid_id')
  if (typeof input.requestKey !== 'string' || !REQUEST_KEY_PATTERN.test(input.requestKey)) {
    return fail(400, 'invalid_request_key')
  }
  const reason = normalizeCorrectionReason(input.reason)
  if (!reason) return fail(400, 'reason_required')
  const { data, error } = await admin.rpc('withdraw_manual_carrier_document', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: input.orderId, p_document: input.documentId,
    p_request_key: input.requestKey, p_reason: reason, p_ack_sent: input.acknowledgeSent === true,
  })
  if (error) return mapRpcFailure(error)
  const out = (data ?? {}) as RpcOutcome
  if (out.ok !== true) return fail(409, out.reason ?? 'rejected')
  return { ok: true, status: 200, body: { status: 'withdrawn', changed: out.changed === true, was_sent: out.was_sent === true } }
}

export async function restartManualCarrierPackaging(
  ctx: LogisticsCaller, admin: SupabaseClient,
  input: { orderId: string; requestKey: unknown; reason: unknown; acknowledgeSent: boolean },
): Promise<ServiceResult<{ status: 'restarted'; changed: boolean; had_sent_message: boolean }>> {
  if (!isUuid(input.orderId)) return fail(400, 'invalid_order_id')
  if (typeof input.requestKey !== 'string' || !REQUEST_KEY_PATTERN.test(input.requestKey)) {
    return fail(400, 'invalid_request_key')
  }
  const reason = normalizeCorrectionReason(input.reason)
  if (!reason) return fail(400, 'reason_required')
  const { data, error } = await admin.rpc('restart_manual_carrier_packaging', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: input.orderId,
    p_request_key: input.requestKey, p_reason: reason, p_ack_sent: input.acknowledgeSent === true,
  })
  if (error) return mapRpcFailure(error)
  const out = (data ?? {}) as RpcOutcome
  if (out.ok !== true) return fail(409, out.reason ?? 'rejected')
  return { ok: true, status: 200, body: { status: 'restarted', changed: out.changed === true, had_sent_message: out.had_sent_message === true } }
}

export interface ReceiptWithdrawalView {
  id: string; document_id: string; original_filename: string | null; reason: string
  actor_name: string | null; actor_role: string; was_sent: boolean; created_at: string
}
export interface PackagingRestartView {
  id: string; reason: string; actor_name: string | null; actor_role: string
  from_status: string; had_sent_message: boolean; historical_photo_count: number; created_at: string
}

/** Read-only visible history of corrections for one order (RLS applies to every read). */
export async function listManualCorrections(
  ctx: LogisticsCaller, orderId: string,
): Promise<ServiceResult<{ receipt_withdrawals: ReceiptWithdrawalView[]; packaging_restarts: PackagingRestartView[] }>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  const { data: order, error: orderError } = await ctx.supabase.from('order_confirmations')
    .select('id').eq('account_id', ctx.accountId).eq('id', orderId).maybeSingle()
  if (orderError) return fail(500, 'internal_error')
  if (!order) return fail(404, 'not_found')
  const [withdrawals, restarts, documents] = await Promise.all([
    ctx.supabase.from('order_manual_carrier_document_withdrawals')
      .select('id, document_id, reason, actor_user_id, actor_role, was_sent, created_at')
      .eq('account_id', ctx.accountId).eq('order_id', orderId).order('created_at', { ascending: false }).limit(50),
    ctx.supabase.from('order_manual_packaging_restarts')
      .select('id, reason, actor_user_id, actor_role, from_status, had_sent_message, historical_evidence_ids, created_at')
      .eq('account_id', ctx.accountId).eq('order_id', orderId).order('created_at', { ascending: false }).limit(50),
    ctx.supabase.from('order_manual_carrier_documents').select('id, original_filename')
      .eq('account_id', ctx.accountId).eq('order_id', orderId),
  ])
  if (withdrawals.error || restarts.error || documents.error) return fail(503, 'corrections_unavailable')
  const actorIds = [...new Set([
    ...(withdrawals.data ?? []).map((w) => w.actor_user_id as string),
    ...(restarts.data ?? []).map((r) => r.actor_user_id as string),
  ])]
  const names = new Map<string, string>()
  if (actorIds.length > 0) {
    const { data: profiles } = await ctx.supabase.from('profiles').select('user_id, full_name')
      .eq('account_id', ctx.accountId).in('user_id', actorIds)
    for (const p of profiles ?? []) {
      const name = typeof p.full_name === 'string' ? p.full_name.trim() : ''
      if (name) names.set(p.user_id as string, name)
    }
  }
  const files = new Map((documents.data ?? []).map((d) => [d.id as string, d.original_filename as string]))
  return {
    ok: true, status: 200,
    body: {
      receipt_withdrawals: (withdrawals.data ?? []).map((w) => ({
        id: w.id as string, document_id: w.document_id as string,
        original_filename: files.get(w.document_id as string) ?? null, reason: w.reason as string,
        actor_name: names.get(w.actor_user_id as string) ?? null, actor_role: w.actor_role as string,
        was_sent: w.was_sent === true, created_at: w.created_at as string,
      })),
      packaging_restarts: (restarts.data ?? []).map((r) => ({
        id: r.id as string, reason: r.reason as string, actor_name: names.get(r.actor_user_id as string) ?? null,
        actor_role: r.actor_role as string, from_status: r.from_status as string,
        had_sent_message: r.had_sent_message === true,
        historical_photo_count: Array.isArray(r.historical_evidence_ids) ? r.historical_evidence_ids.length : 0,
        created_at: r.created_at as string,
      })),
    },
  }
}
