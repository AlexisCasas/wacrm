import { randomUUID } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { MAX_DOCUMENT_BYTES, ORDER_DOCS_BUCKET, REQUEST_KEY_PATTERN, SIGNED_URL_TTL_SECONDS } from '@/lib/orders/logistics/constants'
import { isUuid, safeFileName, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'
import type { ManualHeaderDocumentSource } from '@/lib/orders/manual-packaging-header'

// Packed-parcel photo for MANUAL agencies (header of the packaging template).
// Separate from the transport receipt and from Shalom evidence/vouchers/payments.
// No OCR, no message, no state change.
export interface ManualPackagingEvidenceView {
  id: string
  order_id: string
  original_filename: string
  mime_type: string
  size_bytes: number
  created_at: string
}
const COLS = 'id, order_id, original_filename, mime_type, size_bytes, created_at' as const
const HEADER_MIMES = ['image/jpeg', 'image/png']

async function cleanup(admin: SupabaseClient, path: string) {
  try { await admin.storage.from(ORDER_DOCS_BUCKET).remove([path]) } catch { /* private orphan */ }
}

export async function uploadManualPackagingEvidence(
  ctx: LogisticsCaller, admin: SupabaseClient,
  input: { orderId: string; requestKey: string; fileName: string; bytes: Uint8Array },
): Promise<ServiceResult<{ evidence: ManualPackagingEvidenceView; created: boolean }>> {
  if (!isUuid(input.orderId)) return fail(400, 'invalid_order_id')
  if (!REQUEST_KEY_PATTERN.test(input.requestKey)) return fail(400, 'invalid_request_key')
  if (input.bytes.byteLength === 0) return fail(400, 'empty_file')
  if (input.bytes.byteLength > MAX_DOCUMENT_BYTES) return fail(413, 'file_too_large')
  // Real content type from magic bytes; the client-declared type is never trusted.
  const mime = sniffMime(input.bytes)
  if (!mime || !HEADER_MIMES.includes(mime)) return fail(415, 'unsupported_file_type')
  const hash = sha256Hex(input.bytes)

  const { data: mode, error: modeError } = await ctx.supabase.from('order_tracking_modes')
    .select('tracking_mode').eq('account_id', ctx.accountId).eq('order_id', input.orderId).maybeSingle()
  if (modeError) return fail(503, 'tracking_mode_unavailable')
  if (mode?.tracking_mode !== 'manual') return fail(409, 'manual_mode_required')

  const { data: existing, error: existingError } = await ctx.supabase
    .from('order_manual_packaging_evidence').select(`${COLS}, content_hash`)
    .eq('account_id', ctx.accountId).eq('request_key', input.requestKey).maybeSingle()
  if (existingError) return fail(503, 'document_store_unavailable')
  if (existing) {
    if (existing.order_id !== input.orderId || existing.content_hash !== hash) return fail(409, 'request_key_conflict')
    const { content_hash: _h, ...view } = existing
    void _h
    return { ok: true, status: 200, body: { evidence: view as ManualPackagingEvidenceView, created: false } }
  }

  const id = randomUUID()
  const fileName = safeFileName(input.fileName, mime)
  const path = `account-${ctx.accountId}/orders/${input.orderId}/manual-packaging-evidence/${id}/${fileName}`
  const { error: storageError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .upload(path, input.bytes, { contentType: mime, upsert: false })
  if (storageError) return fail(502, 'storage_failed')

  const { data: registered, error: rpcError } = await admin.rpc('register_manual_packaging_evidence', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: input.orderId, p_doc_id: id,
    p_request_key: input.requestKey, p_storage_path: path, p_filename: fileName,
    p_mime: mime, p_size: input.bytes.byteLength, p_hash: hash,
  })
  if (rpcError) {
    await cleanup(admin, path)
    console.error('[manual-packaging-evidence] register failed:', rpcError.code)
    return fail(rpcError.code === '42501' ? 404 : 500, rpcError.code === '42501' ? 'not_found' : 'internal_error')
  }
  const out = (registered ?? {}) as { ok?: boolean; created?: boolean; document_id?: string; reason?: string }
  if (out.ok !== true || !out.document_id) {
    await cleanup(admin, path)
    return fail(409, out.reason ?? 'rejected')
  }
  if (out.created === false) await cleanup(admin, path)

  const { data: row, error: readError } = await ctx.supabase.from('order_manual_packaging_evidence').select(COLS)
    .eq('account_id', ctx.accountId).eq('order_id', input.orderId).eq('id', out.document_id).maybeSingle()
  if (readError || !row) return fail(500, 'internal_error')
  return { ok: true, status: out.created === false ? 200 : 201, body: { evidence: row as ManualPackagingEvidenceView, created: out.created !== false } }
}

/**
 * Start of the CURRENT packaging cycle, or null when there is none (never started, or restarted and not yet reopened). Photos created before it
 * belong to an earlier cycle (FIX-02 restart) and are history: never offered, never sent.
 */
export async function currentPackagingCycleStart(
  db: SupabaseClient, accountId: string, orderId: string,
): Promise<{ ok: true; startedAt: string | null } | { ok: false }> {
  const { data, error } = await db.from('order_manual_carrier_packaging')
    .select('status, started_at').eq('account_id', accountId).eq('order_id', orderId).maybeSingle()
  if (error) return { ok: false }
  return { ok: true, startedAt: data && data.status !== 'restarted' ? (data.started_at as string) : null }
}

export async function listManualPackagingEvidence(
  ctx: LogisticsCaller, orderId: string,
): Promise<ServiceResult<{ evidence: ManualPackagingEvidenceView[]; historical_evidence: ManualPackagingEvidenceView[] }>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  const { data: order, error: orderError } = await ctx.supabase.from('order_confirmations')
    .select('id').eq('account_id', ctx.accountId).eq('id', orderId).maybeSingle()
  if (orderError) return fail(500, 'internal_error')
  if (!order) return fail(404, 'not_found')
  const { data, error } = await ctx.supabase.from('order_manual_packaging_evidence').select(COLS)
    .eq('account_id', ctx.accountId).eq('order_id', orderId)
    .order('created_at', { ascending: false }).limit(40)
  if (error) return fail(503, 'document_store_unavailable')
  const cycle = await currentPackagingCycleStart(ctx.supabase, ctx.accountId, orderId)
  if (!cycle.ok) return fail(503, 'document_store_unavailable')
  const rows = (data ?? []) as ManualPackagingEvidenceView[]
  const isCurrent = (r: ManualPackagingEvidenceView) =>
    cycle.startedAt !== null && Date.parse(r.created_at) >= Date.parse(cycle.startedAt)
  return {
    ok: true, status: 200,
    body: { evidence: rows.filter(isCurrent), historical_evidence: rows.filter((r) => !isCurrent(r)) },
  }
}

/** Header source: EXACTLY the photo the operator selected (account + order + id) AND taken in the current packaging cycle. */
export const dbManualHeaderSource: ManualHeaderDocumentSource = async (admin, accountId, orderId, evidenceId) => {
  if (!evidenceId) return null
  const cycle = await currentPackagingCycleStart(admin, accountId, orderId)
  if (!cycle.ok || cycle.startedAt === null) return null
  const { data, error } = await admin.from('order_manual_packaging_evidence')
    .select('account_id, order_id, storage_bucket, storage_path, mime_type, created_at')
    .eq('account_id', accountId).eq('order_id', orderId).eq('id', evidenceId).maybeSingle()
  if (error || !data) return null
  if (Date.parse(data.created_at as string) < Date.parse(cycle.startedAt)) return null
  return data as { account_id: string; order_id: string; storage_bucket: string; storage_path: string; mime_type: string }
}

/** Short-lived preview URL for the operator (RLS-scoped read of the row, then service-role signing). */
export async function manualPackagingEvidenceSignedUrl(
  ctx: LogisticsCaller, admin: SupabaseClient, orderId: string, evidenceId: string,
): Promise<ServiceResult<{ url: string; expires_in: number; mime_type: string }>> {
  if (!isUuid(orderId) || !isUuid(evidenceId)) return fail(400, 'invalid_id')
  const { data, error } = await ctx.supabase.from('order_manual_packaging_evidence')
    .select('storage_path, mime_type')
    .eq('account_id', ctx.accountId).eq('order_id', orderId).eq('id', evidenceId).maybeSingle()
  if (error) return fail(503, 'document_store_unavailable')
  if (!data) return fail(404, 'not_found')
  const { data: signed, error: signedError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .createSignedUrl(data.storage_path, SIGNED_URL_TTL_SECONDS)
  if (signedError || !signed?.signedUrl) return fail(502, 'storage_failed')
  return { ok: true, status: 200, body: { url: signed.signedUrl, expires_in: SIGNED_URL_TTL_SECONDS, mime_type: data.mime_type } }
}
