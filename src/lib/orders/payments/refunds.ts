// F3-03 (D-NR-03): record a refund that was made OUTSIDE WACRM for a cancelled order, with its proof. WACRM moves no money and edits no
// payment, order or cancellation. Records are immutable; a Supervisor voids a wrong one with a reason. Off per account by default.
import { randomUUID } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { MAX_DOCUMENT_BYTES, ORDER_DOCS_BUCKET, SIGNED_URL_TTL_SECONDS } from '@/lib/orders/logistics/constants'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isAllowedMime, safeFileName, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const KEY = /^[A-Za-z0-9_-]{8,100}$/
const AMOUNT = /^\d{1,8}(\.\d{1,2})?$/
const DATE = /^\d{4}-\d{2}-\d{2}$/
const REFUSALS = ['order_not_cancelled', 'refund_not_required', 'duplicate_refund', 'exceeds_paid']

export interface RefundView {
  id: string
  amount: number
  method: string
  operation_number: string
  refunded_on: string
  note: string
  actor_name: string
  created_at: string
  voided: { reason: string; actor_name: string; created_at: string } | null
}

export interface RefundSummary {
  can_record: boolean
  required: number
  recorded: number
  remaining: number
  refunds: RefundView[]
}

/** The switch. A missing table, missing row or read error all mean disabled. */
async function refuseDisabled(ctx: AccountContext, admin: Pick<SupabaseClient, 'from'>) {
  const { data, error } = await admin.from('order_cancellation_refund_settings').select('recording_enabled').eq('account_id', ctx.accountId).maybeSingle()
  return error || (data as { recording_enabled?: boolean } | null)?.recording_enabled !== true ? fail(403, 'feature_disabled') : null
}

export async function listCancellationRefunds(
  ctx: AccountContext, admin: SupabaseClient, orderId: string, isSupervisor: boolean,
): Promise<ServiceResult<RefundSummary>> {
  if (!UUID.test(orderId)) return fail(400, 'invalid_order_id')
  const disabled = await refuseDisabled(ctx, admin)
  if (disabled) return disabled
  // Everything below is read with the caller's own identity (RLS).
  const [cancellation, refunds, voids] = await Promise.all([
    ctx.supabase.from('order_cancellations').select('paid_confirmed, refund_required').eq('account_id', ctx.accountId).eq('order_id', orderId).maybeSingle(),
    ctx.supabase.from('order_cancellation_refunds').select('id, amount, method, operation_number, refunded_on, note, actor_name, created_at')
      .eq('account_id', ctx.accountId).eq('order_id', orderId).order('created_at', { ascending: true }).limit(100),
    ctx.supabase.from('order_cancellation_refund_voids').select('refund_id, reason, actor_name, created_at')
      .eq('account_id', ctx.accountId).eq('order_id', orderId).limit(100),
  ])
  if (cancellation.error || refunds.error || voids.error) return fail(500, 'internal_error')
  const cancelled = cancellation.data as { paid_confirmed: number | string; refund_required: boolean } | null
  if (!cancelled) return fail(404, 'not_found')
  const voided = new Map(((voids.data ?? []) as Array<{ refund_id: string; reason: string; actor_name: string; created_at: string }>)
    .map((v) => [v.refund_id, { reason: v.reason, actor_name: v.actor_name, created_at: v.created_at }]))
  const rows = ((refunds.data ?? []) as Array<Omit<RefundView, 'voided' | 'amount'> & { amount: number | string }>)
    .map((r) => ({ ...r, amount: Number(r.amount), voided: voided.get(r.id) ?? null }))
  const cents = (value: number) => Math.round(value * 100)
  const required = cancelled.refund_required ? cents(Number(cancelled.paid_confirmed)) : 0
  const recorded = rows.reduce((sum, r) => (r.voided ? sum : sum + cents(r.amount)), 0)
  return { ok: true, status: 200, body: {
    can_record: isSupervisor, required: required / 100, recorded: recorded / 100, remaining: Math.max(required - recorded, 0) / 100, refunds: rows,
  } }
}

export interface RecordRefundInput {
  fileName: string
  bytes: Uint8Array
  requestKey: string
  amount: string
  method: string
  operationNumber: string
  refundedOn: string
  note: string
}

export async function recordCancellationRefund(
  ctx: AccountContext, admin: SupabaseClient, orderId: string, input: RecordRefundInput,
): Promise<ServiceResult<{ refund_id: string; replayed: boolean }>> {
  const amount = input.amount.trim().replace(',', '.')
  const method = input.method.trim()
  const operation = input.operationNumber.trim()
  const note = input.note.trim()
  if (!UUID.test(orderId) || !KEY.test(input.requestKey) || !AMOUNT.test(amount) || Number(amount) <= 0 || !DATE.test(input.refundedOn) ||
      !method || method.length > 40 || !operation || operation.length > 60 || !note || note.length > 300) {
    return fail(400, 'invalid_request')
  }
  if (input.bytes.length === 0) return fail(400, 'file_required')
  if (input.bytes.length > MAX_DOCUMENT_BYTES) return fail(413, 'file_too_large')
  const mime = sniffMime(input.bytes)
  if (!isAllowedMime(mime)) return fail(415, 'unsupported_file_type')
  const disabled = await refuseDisabled(ctx, admin)
  if (disabled) return disabled
  // A foreign or not-cancelled order stores nothing.
  const { data: cancellation, error: cancellationError } = await ctx.supabase.from('order_cancellations')
    .select('order_id').eq('account_id', ctx.accountId).eq('order_id', orderId).maybeSingle()
  if (cancellationError) return fail(500, 'internal_error')
  if (!cancellation) return fail(404, 'not_found')

  const refundId = randomUUID()
  const path = `account-${ctx.accountId}/orders/${orderId}/refund-proofs/${refundId}/${safeFileName(input.fileName, mime)}`
  const bucket = admin.storage.from(ORDER_DOCS_BUCKET)
  const { error: uploadError } = await bucket.upload(path, input.bytes, { contentType: mime, upsert: false })
  if (uploadError) return fail(502, 'storage_failed')

  const { data, error } = await admin.rpc('record_order_cancellation_refund', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId, p_request_key: input.requestKey, p_refund: refundId,
    p_amount: amount, p_method: method, p_operation_number: operation, p_refunded_on: input.refundedOn, p_note: note,
    p_storage_path: path, p_sha256: sha256Hex(input.bytes), p_mime: mime, p_size: input.bytes.length,
  })
  if (error) {
    // A database error code means the transaction rolled back. Without one the outcome is unknown: keep the file.
    if (error.code) await bucket.remove([path])
    if (error.code === '42501') return fail(403, 'forbidden')
    if (error.code === '22023') return fail(409, 'request_conflict')
    console.error('[refunds] record failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = (data ?? {}) as Record<string, unknown>
  if (result.ok === false) {
    await bucket.remove([path])
    return fail(409, REFUSALS.includes(String(result.reason)) ? String(result.reason) : 'request_conflict')
  }
  if (result.ok !== true || typeof result.refund_id !== 'string') return fail(500, 'internal_error')
  // A retry of an accepted request: the first record and its file stand, this upload is a duplicate.
  if (result.replayed === true && result.refund_id !== refundId) await bucket.remove([path])
  return { ok: true, status: 200, body: { refund_id: result.refund_id, replayed: result.replayed === true } }
}

export async function voidCancellationRefund(
  ctx: AccountContext, admin: SupabaseClient, orderId: string, refundId: string, reason: unknown,
): Promise<ServiceResult<{ changed: boolean }>> {
  const text = typeof reason === 'string' ? reason.trim() : ''
  if (!UUID.test(orderId) || !UUID.test(refundId) || !text || text.length > 300) return fail(400, 'invalid_request')
  const disabled = await refuseDisabled(ctx, admin)
  if (disabled) return disabled
  const { data, error } = await admin.rpc('void_order_cancellation_refund', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId, p_refund: refundId, p_reason: text,
  })
  if (error) return error.code === '42501' ? fail(403, 'forbidden') : fail(500, 'internal_error')
  return { ok: true, status: 200, body: { changed: (data as { changed?: unknown } | null)?.changed === true } }
}

/** Short-lived link to a refund proof. The row is read through the caller's RLS; the storage path is never returned. */
export async function readRefundProof(
  ctx: AccountContext, admin: SupabaseClient, orderId: string, refundId: string,
): Promise<ServiceResult<{ url: string; expires_in: number }>> {
  if (!UUID.test(orderId) || !UUID.test(refundId)) return fail(400, 'invalid_request')
  const disabled = await refuseDisabled(ctx, admin)
  if (disabled) return disabled
  const { data, error } = await ctx.supabase.from('order_cancellation_refunds')
    .select('storage_path').eq('account_id', ctx.accountId).eq('order_id', orderId).eq('id', refundId).maybeSingle()
  if (error) return fail(500, 'internal_error')
  if (!data) return fail(404, 'not_found')
  const { data: signed, error: signError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .createSignedUrl((data as { storage_path: string }).storage_path, SIGNED_URL_TTL_SECONDS)
  if (signError || !signed) return fail(502, 'storage_failed')
  return { ok: true, status: 200, body: { url: signed.signedUrl, expires_in: SIGNED_URL_TTL_SECONDS } }
}
