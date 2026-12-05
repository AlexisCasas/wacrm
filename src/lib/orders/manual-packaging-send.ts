import type { SupabaseClient } from '@supabase/supabase-js'

import { ForbiddenError } from '@/lib/auth/account'
import { assertConversationOperationalAccess } from '@/lib/conversations/operational-access'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { REQUEST_KEY_PATTERN } from '@/lib/orders/logistics/constants'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'
import { classifySendError } from '@/lib/orders/logistics/packaging'
import { resolveManualPackagingHeader, type ManualHeaderDocumentSource } from '@/lib/orders/manual-packaging-header'
import { dbManualHeaderSource } from '@/lib/orders/manual-packaging-evidence'
import { prepareManualPackagingTemplate } from '@/lib/orders/manual-packaging-template'
import { sendMessageToConversation, type SendMessageParams, type SendMessageResult } from '@/lib/whatsapp/send-message'

export interface ManualPackagingSendResult {
  dispatch_id: string
  status: 'sent'
  order_status: 'processed'
  replay?: boolean
}

type SendFn = (db: SupabaseClient, account: string, params: SendMessageParams) => Promise<SendMessageResult>

/**
 * Separate manual-only packaging transport. Never calls Shalom's dispatch RPCs.
 * Call exclusively from a gated, session-authenticated server endpoint.
 * In local QA inject a fake sendMessage; NEVER use customer contacts.
 */
export async function sendManualPackagingTemplate(
  ctx: LogisticsCaller,
  admin: SupabaseClient,
  orderId: string,
  requestKey: string,
  sendMessage: SendFn = sendMessageToConversation,
  headerSource: ManualHeaderDocumentSource = dbManualHeaderSource,
  evidenceId?: string,
): Promise<ServiceResult<ManualPackagingSendResult>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  if (!REQUEST_KEY_PATTERN.test(requestKey)) return fail(400, 'invalid_request_key')

  // Idempotent replay BEFORE preparation: a processed order is not in 'packing'
  // and would otherwise reject an already completed request.
  const { data: prior, error: priorError } = await ctx.supabase
    .from('order_manual_packaging_dispatches')
    .select('id, status, request_key, order_manual_packaging_dispatch_supersessions(dispatch_id)')
    .eq('account_id', ctx.accountId).eq('order_id', orderId).eq('request_key', requestKey).maybeSingle()
  if (priorError) return fail(503, 'manual_dispatch_unavailable')
  // FIX-02: a dispatch superseded by a Supervisor restart belongs to a closed cycle; its key is retired for good.
  const supersession = (prior as { order_manual_packaging_dispatch_supersessions?: unknown } | null)
    ?.order_manual_packaging_dispatch_supersessions
  if (prior && (Array.isArray(supersession) ? supersession.length > 0 : Boolean(supersession))) {
    return fail(409, 'request_key_retired')
  }
  if (prior?.status === 'sent') {
    return { ok: true, status: 200, body: { dispatch_id: prior.id, status: 'sent', order_status: 'processed', replay: true } }
  }
  if (prior?.status === 'sending' || prior?.status === 'uncertain' || prior?.status === 'claimed') {
    return fail(409, 'dispatch_open', { dispatch_id: prior.id })
  }

  const prepared = await prepareManualPackagingTemplate(admin, ctx.accountId, orderId)
  if (!prepared.ok) return prepared
  try {
    await assertConversationOperationalAccess(ctx.supabase, ctx.accountId, prepared.body.conversationId)
  } catch (error) {
    return error instanceof ForbiddenError ? fail(403, 'conversation_forbidden') : fail(500, 'access_check_failed')
  }

  // Media header (image/document): validated and signed BEFORE the claim, so a
  // missing/incompatible file leaves no ledger row and never reaches Meta.
  const header = await resolveManualPackagingHeader(
    admin, ctx.accountId, orderId, prepared.body.headerType, headerSource, evidenceId)
  if (!header.ok) return header

  const { data: claimed, error: claimError } = await admin.rpc('claim_manual_packaging_dispatch', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId,
    p_request_key: requestKey, p_template_name: prepared.body.name,
    p_template_language: prepared.body.language,
  })
  if (claimError) return fail(500, 'dispatch_claim_failed')
  const claim = (claimed ?? {}) as { ok?: boolean; replay?: boolean; reason?: string; dispatch_id?: string }
  if (claim.ok !== true || !claim.dispatch_id) return fail(409, claim.reason ?? 'dispatch_refused')
  if (claim.replay) {
    return { ok: true, status: 200, body: { dispatch_id: claim.dispatch_id, status: 'sent', order_status: 'processed', replay: true } }
  }

  const { data: marked, error: markError } = await admin.rpc('mark_manual_packaging_dispatch_sending', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_dispatch: claim.dispatch_id,
  })
  if (markError || (marked as { ok?: boolean } | null)?.ok !== true) {
    // Never call WhatsApp unless we have an exclusive 'sending' claim.
    return fail(409, 'dispatch_mark_failed', { dispatch_id: claim.dispatch_id })
  }

  let sent: SendMessageResult
  try {
    sent = await sendMessage(ctx.supabase, ctx.accountId, {
      conversationId: prepared.body.conversationId,
      messageType: 'template',
      templateName: prepared.body.name,
      templateLanguage: prepared.body.language,
      templateParams: prepared.body.params,
      templateMessageParams: {
        body: prepared.body.params,
        ...(header.body.headerMediaUrl ? { headerMediaUrl: header.body.headerMediaUrl } : {}),
      },
      origin: 'manual_reply',
      actor: { userId: ctx.userId },
      senderId: ctx.userId,
      // Operational template delivery is not a human reading the inbox.
      markConversationRead: false,
    })
  } catch (error) {
    const verdict = classifySendError(error)
    const { data: recorded, error: recordError } = await admin.rpc('finish_manual_packaging_dispatch', {
      p_account: ctx.accountId, p_actor: ctx.userId, p_dispatch: claim.dispatch_id,
      p_outcome: verdict.outcome, p_error_code: verdict.code,
      p_wamid: null, p_message_row_id: null,
    })
    if (recordError || (recorded as { ok?: boolean } | null)?.ok !== true) {
      // DB outcome unknown: never retry the Meta call automatically.
      return fail(409, 'dispatch_record_uncertain', { dispatch_id: claim.dispatch_id })
    }
    return fail(verdict.outcome === 'failed' ? 502 : 409,
      verdict.outcome === 'failed' ? 'send_failed' : 'send_uncertain', { dispatch_id: claim.dispatch_id })
  }

  const { data: finished, error: finishError } = await admin.rpc('finish_manual_packaging_dispatch', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_dispatch: claim.dispatch_id,
    p_outcome: 'sent', p_wamid: sent.whatsappMessageId, p_message_row_id: sent.messageId,
    p_error_code: null,
  })
  if (finishError || (finished as { ok?: boolean } | null)?.ok !== true) {
    // Meta accepted the message, but recording failed. Do not send again.
    return fail(409, 'dispatch_record_uncertain', { dispatch_id: claim.dispatch_id })
  }
  return { ok: true, status: 200, body: { dispatch_id: claim.dispatch_id, status: 'sent', order_status: 'processed' } }
}
