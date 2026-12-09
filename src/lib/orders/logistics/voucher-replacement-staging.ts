import { randomUUID } from 'node:crypto'

import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { MAX_DOCUMENT_BYTES, ORDER_DOCS_BUCKET, REQUEST_KEY_PATTERN } from '@/lib/orders/logistics/constants'
import { fail, mapRpcError, removeObject, type ServiceResult } from '@/lib/orders/logistics/documents'
import { buildDocumentPath, isAllowedMime, isUuid, safeFileName, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'
import { isVoucherReplacementReason, type VoucherReplacementReason } from '@/lib/orders/logistics/voucher-replacement-policy'

export interface ReplacementCandidate {
  id: string
  order_id: string
  replaces_document_id: string
  original_filename: string
  reason: VoucherReplacementReason
  status: 'pending_review' | 'approved' | 'rejected' | 'withdrawn'
  created_at: string
  row_version: number
  reviewed_guide_number: string | null
  reviewed_guide_code: string | null
  reviewed_destination: string | null
  reviewed_dni: string | null
  reviewed_at: string | null
}

export const REPLACEMENT_CANDIDATE_COLUMNS =
  'id, order_id, replaces_document_id, original_filename, reason, status, created_at, row_version, reviewed_guide_number, reviewed_guide_code, reviewed_destination, reviewed_dni, reviewed_at'

export interface StageCandidateInput {
  orderId: string
  requestKey: string
  reason: unknown
  fileName: string
  bytes: Uint8Array
}

/**
 * The file lives in the same PRIVATE order-docs bucket, but a separate staging
 * table holds its metadata. The live order_documents/order_logistics records are
 * NEVER changed here. A later explicit approval will require another RPC.
 */
export async function stageReplacementCandidate(
  ctx: Pick<LogisticsCaller, 'userId' | 'accountId'>,
  admin: SupabaseClient,
  input: StageCandidateInput,
  newId: () => string = randomUUID,
): Promise<ServiceResult<{ candidate: ReplacementCandidate; created: boolean }>> {
  if (!isUuid(input.orderId)) return fail(400, 'invalid_order_id')
  if (!REQUEST_KEY_PATTERN.test(input.requestKey)) return fail(400, 'invalid_request_key')
  if (!isVoucherReplacementReason(input.reason)) return fail(400, 'invalid_reason')
  if (input.bytes.length === 0) return fail(400, 'empty_file')
  if (input.bytes.length > MAX_DOCUMENT_BYTES) return fail(413, 'file_too_large', { max_bytes: MAX_DOCUMENT_BYTES })

  const mime = sniffMime(input.bytes)
  if (!isAllowedMime(mime)) return fail(415, 'unsupported_file_type')
  const contentHash = sha256Hex(input.bytes)

  // Do not re-upload an already recorded intent, or rebind the same key to a
  // different order/reason/file. The RPC repeats this under a per-order lock.
  const current = await admin.from('order_voucher_replacement_candidates')
    .select('id, order_id, reason, content_hash')
    .eq('account_id', ctx.accountId).eq('request_key', input.requestKey).maybeSingle()
  if (current.error) return fail(500, 'internal_error')
  if (current.data) {
    if (current.data.order_id !== input.orderId ||
        current.data.reason !== input.reason ||
        current.data.content_hash !== contentHash) return fail(409, 'request_key_conflict')
    const saved = await admin.from('order_voucher_replacement_candidates')
      .select(REPLACEMENT_CANDIDATE_COLUMNS)
      .eq('account_id', ctx.accountId).eq('id', current.data.id).maybeSingle()
    if (saved.error || !saved.data) return fail(500, 'internal_error')
    return { ok: true, status: 200, body: { candidate: saved.data as ReplacementCandidate, created: false } }
  }

  const candidateId = newId()
  const filename = safeFileName(input.fileName, mime)
  const path = buildDocumentPath({
    accountId: ctx.accountId, orderId: input.orderId,
    folder: 'vouchers', documentId: candidateId, fileName: filename,
  })
  const { error: uploadError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .upload(path, input.bytes, { contentType: mime, upsert: false })
  if (uploadError) return fail(502, 'storage_failed')

  const { data: result, error } = await admin.rpc('stage_shalom_voucher_replacement', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_order: input.orderId,
    p_candidate_id: candidateId,
    p_request_key: input.requestKey,
    p_reason: input.reason,
    p_storage_path: path,
    p_filename: filename,
    p_mime: mime,
    p_size: input.bytes.length,
    p_hash: contentHash,
  })
  if (error) {
    await removeObject(admin, path)
    return mapRpcError(error)
  }

  const answer = (result ?? {}) as { ok?: boolean; reason?: string; candidate_id?: string; created?: boolean }
  if (answer.ok !== true || !answer.candidate_id) {
    await removeObject(admin, path)
    return fail(answer.reason === 'feature_disabled' ? 403 : 409, answer.reason ?? 'rejected')
  }
  if (answer.created === false) await removeObject(admin, path)

  const saved = await admin.from('order_voucher_replacement_candidates')
    .select(REPLACEMENT_CANDIDATE_COLUMNS)
    .eq('account_id', ctx.accountId).eq('id', answer.candidate_id).maybeSingle()
  if (saved.error || !saved.data) return fail(500, 'internal_error')
  return { ok: true, status: answer.created === false ? 200 : 201, body: { candidate: saved.data as ReplacementCandidate, created: answer.created !== false } }
}
