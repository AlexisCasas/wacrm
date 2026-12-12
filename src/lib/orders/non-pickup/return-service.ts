// F3-02: confirm that the parcel physically came back, with its evidence file. Stored privately by the server after sniffing the bytes;
// receipt, state change and history are written by one RPC. Receiving a parcel never makes it available for sale.
import { randomUUID } from 'node:crypto'
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { MAX_DOCUMENT_BYTES, ORDER_DOCS_BUCKET, SIGNED_URL_TTL_SECONDS } from '@/lib/orders/logistics/constants'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isAllowedMime, safeFileName, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'
import { refuseNonPickup } from './gate'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const KEY = /^[a-zA-Z0-9_-]{8,100}$/
const CONDITIONS = ['intact', 'damaged', 'incomplete']

export interface ConfirmReturnInput {
  fileName: string
  bytes: Uint8Array
  expectedVersion: number
  requestKey: string
  reason: string
  condition: string
}

export async function confirmNonPickupReturn(
  ctx: AccountContext,
  admin: SupabaseClient,
  caseId: string,
  input: ConfirmReturnInput,
): Promise<ServiceResult<{ case_id: string; row_version: number; replayed: boolean }>> {
  const reason = input.reason.trim()
  if (!UUID.test(caseId) || !Number.isSafeInteger(input.expectedVersion) || input.expectedVersion < 1 ||
      !KEY.test(input.requestKey) || !reason || reason.length > 500 || !CONDITIONS.includes(input.condition)) {
    return fail(400, 'invalid_request')
  }
  if (input.bytes.length === 0) return fail(400, 'file_required')
  if (input.bytes.length > MAX_DOCUMENT_BYTES) return fail(413, 'file_too_large')
  const mime = sniffMime(input.bytes)
  if (!isAllowedMime(mime)) return fail(415, 'unsupported_file_type')
  const refused = await refuseNonPickup(ctx, admin)
  if (refused) return refused

  // The order of the case is read with the caller's own identity: a foreign case does not exist.
  const { data: found, error: caseError } = await ctx.supabase.from('non_pickup_cases')
    .select('order_id').eq('account_id', ctx.accountId).eq('id', caseId).maybeSingle()
  if (caseError) return fail(500, 'internal_error')
  if (!found) return fail(404, 'not_found')

  const receiptId = randomUUID()
  const path = `account-${ctx.accountId}/orders/${(found as { order_id: string }).order_id}/return-receipts/${receiptId}/${safeFileName(input.fileName, mime)}`
  const bucket = admin.storage.from(ORDER_DOCS_BUCKET)
  const { error: uploadError } = await bucket.upload(path, input.bytes, { contentType: mime, upsert: false })
  if (uploadError) return fail(502, 'storage_failed')

  const { data, error } = await admin.rpc('confirm_non_pickup_return', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_case: caseId, p_request_key: input.requestKey,
    p_expected_version: input.expectedVersion, p_reason: reason, p_receipt: receiptId, p_storage_path: path,
    p_sha256: sha256Hex(input.bytes), p_mime: mime, p_size: input.bytes.length, p_condition: input.condition,
  })
  if (error) {
    // A database error code means the transaction rolled back. Without one the outcome is unknown: keep the file.
    if (error.code) await bucket.remove([path])
    if (error.code === '42501') return fail(403, 'forbidden')
    if (error.code === '22023') return fail(409, 'request_conflict')
    console.error('[non-pickup] confirm return failed:', error.code)
    return fail(500, 'internal_error')
  }
  const result = (data ?? {}) as Record<string, unknown>
  if (result.ok === false) {
    await bucket.remove([path])
    if (result.reason === 'logistics_verifier_required') return fail(403, 'logistics_verifier_required')
    return fail(409, result.reason === 'stale_version' ? 'stale_version' : 'invalid_transition')
  }
  if (result.ok !== true || typeof result.row_version !== 'number') return fail(500, 'internal_error')
  // A retry of an already accepted request: the first receipt stands, this upload is a duplicate.
  if (result.replayed === true && result.receipt_id !== receiptId) await bucket.remove([path])
  return { ok: true, status: 200, body: { case_id: caseId, row_version: result.row_version, replayed: result.replayed === true } }
}

/** Short-lived link to the latest return evidence of a case. The row is read through the caller's RLS; the storage path is never returned. */
export async function readReturnReceipt(
  ctx: AccountContext,
  admin: SupabaseClient,
  caseId: string,
): Promise<ServiceResult<{ url: string; expires_in: number; condition: string; received_by: string; created_at: string }>> {
  if (!UUID.test(caseId)) return fail(400, 'invalid_case_id')
  const refused = await refuseNonPickup(ctx, admin)
  if (refused) return refused
  const { data, error } = await ctx.supabase.from('non_pickup_return_receipts')
    .select('storage_path, parcel_condition, received_by_name, created_at')
    .eq('account_id', ctx.accountId).eq('case_id', caseId).order('created_at', { ascending: false }).limit(1).maybeSingle()
  if (error) return fail(500, 'internal_error')
  if (!data) return fail(404, 'not_found')
  const row = data as { storage_path: string; parcel_condition: string; received_by_name: string; created_at: string }
  const { data: signed, error: signError } = await admin.storage.from(ORDER_DOCS_BUCKET).createSignedUrl(row.storage_path, SIGNED_URL_TTL_SECONDS)
  if (signError || !signed) return fail(502, 'storage_failed')
  return { ok: true, status: 200, body: {
    url: signed.signedUrl, expires_in: SIGNED_URL_TTL_SECONDS, condition: row.parcel_condition,
    received_by: row.received_by_name, created_at: row.created_at,
  } }
}
