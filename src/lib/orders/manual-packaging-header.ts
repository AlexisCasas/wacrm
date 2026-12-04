import type { SupabaseClient } from '@supabase/supabase-js'

import { ORDER_DOCS_BUCKET } from '@/lib/orders/logistics/constants'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

/** A stored file that may become the media header of a manual-agency packaging template. */
export interface ManualHeaderDocument {
  account_id: string
  order_id: string
  storage_bucket: string
  storage_path: string
  mime_type: string
}

/**
 * Where the packaging-evidence file of a MANUAL order comes from. Injectable on
 * purpose: the manual model only stores the transport receipt (boleta), which is
 * a different document from the packed-parcel photo the approved template needs.
 * The production source is the dedicated manual packaging photo table
 * (manual-packaging-evidence.ts); it never falls back to the receipt and never
 * reads Shalom's order_logistics evidence. The empty source below is fail-closed.
 */
export type ManualHeaderDocumentSource = (
  admin: SupabaseClient, accountId: string, orderId: string, evidenceId?: string,
) => Promise<ManualHeaderDocument | null>

export const noManualHeaderDocumentSource: ManualHeaderDocumentSource = async () => null

const HEADER_URL_TTL_SECONDS = 600

export interface ManualHeaderMedia {
  /** Short-lived signed URL; undefined when the template has no media header. */
  headerMediaUrl?: string
}

/**
 * Resolves the media header for a manual packaging send. READ ONLY, no message,
 * no ledger row. Any failure is a controlled error BEFORE the dispatch claim, so
 * nothing can reach Meta. Never returns or logs the private storage path.
 */
export async function resolveManualPackagingHeader(
  admin: SupabaseClient, accountId: string, orderId: string, headerType: string | null,
  source: ManualHeaderDocumentSource = noManualHeaderDocumentSource,
  evidenceId?: string,
): Promise<ServiceResult<ManualHeaderMedia>> {
  if (headerType === null || headerType === 'text' || headerType === '') {
    return { ok: true, status: 200, body: {} }
  }
  if (headerType !== 'image' && headerType !== 'document') return fail(409, 'template_header_unsupported')

  // The operator must name the exact photo they saw: never "whatever is latest".
  if (!evidenceId) return fail(409, 'manual_header_evidence_selection_required')
  if (!isUuid(evidenceId)) return fail(400, 'invalid_evidence_id')
  const doc = await source(admin, accountId, orderId, evidenceId)
  if (!doc) return fail(409, 'manual_header_evidence_required')
  // Defence in depth on top of whatever the source query filtered.
  if (doc.account_id !== accountId || doc.order_id !== orderId) return fail(409, 'manual_header_evidence_required')
  const prefix = `account-${accountId}/orders/${orderId}/`
  if (doc.storage_bucket !== ORDER_DOCS_BUCKET || !doc.storage_path.startsWith(prefix) || doc.storage_path.includes('..')) {
    return fail(409, 'manual_header_evidence_required')
  }
  const mime = (doc.mime_type ?? '').toLowerCase()
  const compatible = headerType === 'image'
    ? mime === 'image/jpeg' || mime === 'image/png'
    : mime === 'application/pdf'
  if (!compatible) return fail(409, 'manual_header_type_mismatch')

  const { data: signed, error } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .createSignedUrl(doc.storage_path, HEADER_URL_TTL_SECONDS)
  if (error || !signed?.signedUrl) return fail(502, 'manual_header_storage_failed')
  return { ok: true, status: 200, body: { headerMediaUrl: signed.signedUrl } }
}
