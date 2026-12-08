import { randomUUID } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { MAX_DOCUMENT_BYTES, ORDER_DOCS_BUCKET, REQUEST_KEY_PATTERN, SIGNED_URL_TTL_SECONDS } from '@/lib/orders/logistics/constants'
import { isUuid, isAllowedMime, safeFileName, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'

// Dedicated manual carrier transport receipts. No write to order_documents or payment tables,
// no voucher verification, no OCR and no Shalom registration/poll.
export interface ManualCarrierDocumentView {
  id: string
  order_id: string
  original_filename: string
  mime_type: string
  size_bytes: number
  created_at: string
}
const COLS = 'id, order_id, original_filename, mime_type, size_bytes, created_at' as const

async function cleanup(admin: SupabaseClient, path: string) {
  try { await admin.storage.from(ORDER_DOCS_BUCKET).remove([path]) } catch { /* private orphan, investigate in QA */ }
}

export async function uploadManualCarrierDocument(
  ctx: LogisticsCaller,
  admin: SupabaseClient,
  input: { orderId: string; requestKey: string; fileName: string; bytes: Uint8Array },
): Promise<ServiceResult<{ document: ManualCarrierDocumentView; created: boolean }>> {
  if (!isUuid(input.orderId)) return fail(400, 'invalid_order_id')
  if (!REQUEST_KEY_PATTERN.test(input.requestKey)) return fail(400, 'invalid_request_key')
  if (input.bytes.byteLength === 0) return fail(400, 'empty_file')
  if (input.bytes.byteLength > MAX_DOCUMENT_BYTES) return fail(413, 'file_too_large')
  const mime = sniffMime(input.bytes)
  if (!isAllowedMime(mime)) return fail(415, 'unsupported_file_type')
  const hash = sha256Hex(input.bytes)

  // Verify account and manual mode using caller RLS before touching service-role Storage.
  const { data: mode, error: modeError } = await ctx.supabase.from('order_tracking_modes')
    .select('tracking_mode').eq('account_id', ctx.accountId).eq('order_id', input.orderId).maybeSingle()
  if (modeError) return fail(503, 'tracking_mode_unavailable')
  if (mode?.tracking_mode !== 'manual') return fail(409, 'manual_mode_required')

  const { data: existing, error: existingError } = await ctx.supabase
    .from('order_manual_carrier_documents')
    .select(`${COLS}, content_hash`)
    .eq('account_id', ctx.accountId).eq('request_key', input.requestKey).maybeSingle()
  if (existingError) return fail(503, 'document_store_unavailable')
  if (existing) {
    if (existing.order_id !== input.orderId || existing.content_hash !== hash) return fail(409, 'request_key_conflict')
    const { content_hash: _contentHash, ...view } = existing
    void _contentHash
    return { ok: true, status: 200, body: { document: view as ManualCarrierDocumentView, created: false } }
  }

  const documentId = randomUUID()
  const fileName = safeFileName(input.fileName, mime)
  const path = `account-${ctx.accountId}/orders/${input.orderId}/manual-carrier/${documentId}/${fileName}`
  const { error: storageError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .upload(path, input.bytes, { contentType: mime, upsert: false })
  if (storageError) return fail(502, 'storage_failed')

  const { data: registered, error: rpcError } = await admin.rpc('register_manual_carrier_document', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_order: input.orderId,
    p_doc_id: documentId,
    p_request_key: input.requestKey,
    p_storage_path: path,
    p_filename: fileName,
    p_mime: mime,
    p_size: input.bytes.byteLength,
    p_hash: hash,
  })
  if (rpcError) {
    await cleanup(admin, path)
    console.error('[manual-carrier] register failed:', rpcError.code)
    return fail(rpcError.code === '42501' ? 404 : 500, rpcError.code === '42501' ? 'not_found' : 'internal_error')
  }
  const out = (registered ?? {}) as { ok?: boolean; created?: boolean; document_id?: string; reason?: string }
  if (out.ok !== true || !out.document_id) {
    await cleanup(admin, path)
    return fail(409, out.reason ?? 'rejected')
  }
  if (out.created === false) await cleanup(admin, path)

  const { data: document, error: readError } = await ctx.supabase
    .from('order_manual_carrier_documents').select(COLS)
    .eq('account_id', ctx.accountId).eq('order_id', input.orderId).eq('id', out.document_id).maybeSingle()
  if (readError || !document) return fail(500, 'internal_error')
  return { ok: true, status: out.created === false ? 200 : 201, body: { document: document as ManualCarrierDocumentView, created: out.created !== false } }
}

/** Per-receipt dispatch state the UI needs to offer or hide corrections (no ids, no internals). */
export interface ManualCarrierDocumentState {
  /** A WhatsApp send of this receipt was confirmed. */
  sent: boolean
  /** A send is in flight or uncertain: must be reconciled before any correction. */
  open: boolean
  /** Meta rejected this transport receipt; retry requires a new request key. */
  failed: boolean
  /** Meta confirmed delivery (or a supervised confirmed_sent audit). */
  delivered: boolean
}
export interface ManualCarrierDocumentListItem extends ManualCarrierDocumentView, ManualCarrierDocumentState {}
export interface WithdrawnManualCarrierDocument extends ManualCarrierDocumentView {
  withdrawn_at: string
  withdrawn_reason: string
}

export async function listManualCarrierDocuments(
  ctx: LogisticsCaller, orderId: string, admin: SupabaseClient = ctx.supabase,
): Promise<ServiceResult<{ documents: ManualCarrierDocumentListItem[]; withdrawn_documents: WithdrawnManualCarrierDocument[] }>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  const { data: order, error: orderError } = await ctx.supabase.from('order_confirmations')
    .select('id').eq('account_id', ctx.accountId).eq('id', orderId).maybeSingle()
  if (orderError) return fail(500, 'internal_error')
  if (!order) return fail(404, 'not_found')
  const { data, error } = await ctx.supabase.from('order_manual_carrier_documents')
    .select(COLS).eq('account_id', ctx.accountId).eq('order_id', orderId)
    .order('created_at', { ascending: false }).limit(50)
  if (error) return fail(503, 'document_store_unavailable')
  const [withdrawals, dispatches] = await Promise.all([
    ctx.supabase.from('order_manual_carrier_document_withdrawals')
      .select('document_id, reason, created_at').eq('account_id', ctx.accountId).eq('order_id', orderId),
    ctx.supabase.from('order_manual_carrier_receipt_dispatches')
      .select('document_id, status, message_row_id, resolution').eq('account_id', ctx.accountId).eq('order_id', orderId),
  ])
  if (withdrawals.error || dispatches.error) return fail(503, 'document_store_unavailable')
  // A successful HTTP send is NOT evidence of delivery. Only Meta delivered/read
  // or a supervised, audited confirmation can mark a receipt delivered.
  const messageIds = [...new Set((dispatches.data ?? [])
    .map((d) => d.message_row_id).filter((v): v is string => typeof v === 'string'))]
  let deliveredMessageIds = new Set<string>()
  if (messageIds.length > 0) {
    const messages = await admin.from('messages').select('id').eq('account_id', ctx.accountId)
      .in('id', messageIds).in('status', ['delivered', 'read'])
    if (messages.error) return fail(503, 'document_store_unavailable')
    deliveredMessageIds = new Set((messages.data ?? []).map((m) => m.id))
  }
  const withdrawn = new Map((withdrawals.data ?? []).map((w) => [w.document_id as string, w]))
  const state = (id: string): ManualCarrierDocumentState => {
    const rows = (dispatches.data ?? []).filter((d) => d.document_id === id)
    return {
      sent: rows.some((d) => d.status === 'sent'),
      open: rows.some((d) => ['claimed', 'sending', 'uncertain'].includes(d.status as string)),
      failed: rows.some((d) => d.status === 'failed'),
      delivered: rows.some((d) => d.status === 'sent' &&
        (d.resolution === 'confirmed_sent' ||
         (typeof d.message_row_id === 'string' && deliveredMessageIds.has(d.message_row_id)))),
    }
  }
  const all = (data ?? []) as ManualCarrierDocumentView[]
  // `documents` holds ONLY active receipts, so a withdrawn one can never be offered as a choice.
  return {
    ok: true, status: 200,
    body: {
      documents: all.filter((d) => !withdrawn.has(d.id)).map((d) => ({ ...d, ...state(d.id) })),
      withdrawn_documents: all.filter((d) => withdrawn.has(d.id)).map((d) => ({
        ...d, withdrawn_at: withdrawn.get(d.id)!.created_at as string,
        withdrawn_reason: withdrawn.get(d.id)!.reason as string,
      })),
    },
  }
}

export async function manualCarrierSignedUrl(
  ctx: LogisticsCaller, admin: SupabaseClient, orderId: string, documentId: string,
): Promise<ServiceResult<{ url: string; expires_in: number; filename: string; mime_type: string }>> {
  if (!isUuid(orderId) || !isUuid(documentId)) return fail(400, 'invalid_id')
  const { data, error } = await ctx.supabase.from('order_manual_carrier_documents')
    .select('storage_path, original_filename, mime_type')
    .eq('account_id', ctx.accountId).eq('order_id', orderId).eq('id', documentId).maybeSingle()
  if (error) return fail(503, 'document_store_unavailable')
  if (!data) return fail(404, 'not_found')
  const { data: signed, error: signedError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .createSignedUrl(data.storage_path, SIGNED_URL_TTL_SECONDS)
  if (signedError || !signed?.signedUrl) return fail(502, 'storage_failed')
  return { ok: true, status: 200, body: { url: signed.signedUrl, expires_in: SIGNED_URL_TTL_SECONDS, filename: data.original_filename, mime_type: data.mime_type } }
}
