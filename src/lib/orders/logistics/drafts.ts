import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { fail, mapRpcError, readDocumentView, removeObject, type DocumentView, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

// VOUCHER-DRAFTS-01. A draft is a voucher saved but NOT sent: no OCR, no review, no validation, no logistic advance, no message, no payment effect.
//   submit   draft -> pending_review (from there the EXISTING review flow applies, unchanged)
//   discard  draft -> discarded      (logical deletion, row kept for the audit trail; the private file is then removed)
// The database re-checks flag / area / role, ownership, state, version and the packaging lock inside one transaction (and serializes against a
// concurrent submit / discard of the same document), so these services only translate its answer.

export const DRAFT_ACTIONS = ['submit', 'discard'] as const
export type DraftAction = (typeof DRAFT_ACTIONS)[number]

const RPC: Record<DraftAction, string> = { submit: 'submit_order_voucher_draft', discard: 'discard_order_voucher_draft' }

const REASON_STATUS: Record<string, number> = {
  not_draft: 409,
  stale: 409,
  order_locked: 409,
  order_cancelled: 409,
  not_a_voucher: 400,
}

export async function transitionDraft(
  ctx: Pick<LogisticsCaller, 'userId' | 'accountId'>,
  admin: SupabaseClient,
  documentId: string,
  input: { action: unknown; expectedRowVersion?: unknown },
): Promise<ServiceResult<{ document: DocumentView | null; changed: boolean; status: string }>> {
  if (!isUuid(documentId)) return fail(400, 'invalid_document_id')
  if (typeof input.action !== 'string' || !(DRAFT_ACTIONS as readonly string[]).includes(input.action)) return fail(400, 'invalid_action')
  const action = input.action as DraftAction
  let expected: number | null = null
  if (input.expectedRowVersion !== undefined && input.expectedRowVersion !== null) {
    if (typeof input.expectedRowVersion !== 'number' || !Number.isInteger(input.expectedRowVersion) || input.expectedRowVersion < 1) return fail(400, 'invalid_row_version')
    expected = input.expectedRowVersion
  }

  // The storage path is only needed to remove the file of a DISCARDED draft; read it before the row changes, never return it.
  let storagePath: string | null = null
  if (action === 'discard') {
    const { data } = await admin.from('order_documents').select('storage_path').eq('account_id', ctx.accountId).eq('id', documentId).maybeSingle()
    storagePath = (data as { storage_path?: string } | null)?.storage_path ?? null
  }

  const { data, error } = await admin.rpc(RPC[action], { p_account: ctx.accountId, p_actor: ctx.userId, p_doc: documentId, p_expected_row_version: expected })
  if (error) return mapRpcError(error)

  const out = (data ?? {}) as { ok?: boolean; changed?: boolean; status?: string; reason?: string; row_version?: number }
  if (out.ok !== true) return fail(REASON_STATUS[out.reason ?? ''] ?? 409, out.reason ?? 'rejected', out.row_version ? { row_version: out.row_version } : undefined)

  // Only when THIS call performed the deletion: a replay (changed=false) never touches Storage. Failure leaves a private object without a visible row
  // (the row says `discarded`), never a visible row without its file.
  if (action === 'discard' && out.changed !== false && storagePath) await removeObject(admin, storagePath)

  const document = action === 'discard' ? null : await readDocumentView(admin, ctx.accountId, documentId)
  if (action === 'submit' && !document) return fail(500, 'internal_error')
  return { ok: true, status: 200, body: { document, changed: out.changed !== false, status: out.status ?? (action === 'submit' ? 'pending_review' : 'discarded') } }
}

