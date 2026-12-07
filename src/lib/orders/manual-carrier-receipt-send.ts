import type { SupabaseClient } from '@supabase/supabase-js'
import { ForbiddenError } from '@/lib/auth/account'
import { assertConversationOperationalAccess } from '@/lib/conversations/operational-access'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { ORDER_DOCS_BUCKET, REQUEST_KEY_PATTERN } from '@/lib/orders/logistics/constants'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'
import { classifySendError } from '@/lib/orders/logistics/packaging'
import { resolveTemplateRow } from '@/lib/whatsapp/template-body'
import { extractVariableIndices } from '@/lib/whatsapp/template-validators'
import { manualCarrierTemplateHasShalomContent } from '@/lib/orders/manual-carrier-template-safety'
import { sendMessageToConversation, type SendMessageParams, type SendMessageResult } from '@/lib/whatsapp/send-message'

type SendFn = (db: SupabaseClient, account: string, params: SendMessageParams) => Promise<SendMessageResult>
type SendResult = { dispatch_id: string; status: 'sent'; replay?: boolean }

/** Manually send a previously uploaded shipping receipt; never a payment voucher.
 * Requires separate feature flags at the HTTP entry point. Inject a fake sender in QA.
 */
export async function sendManualCarrierReceipt(
  ctx: LogisticsCaller, admin: SupabaseClient, orderId: string, documentId: string,
  requestKey: string, sendMessage: SendFn = sendMessageToConversation,
): Promise<ServiceResult<SendResult>> {
  if (!isUuid(orderId) || !isUuid(documentId)) return fail(400, 'invalid_id')
  if (typeof requestKey !== 'string' || !REQUEST_KEY_PATTERN.test(requestKey)) return fail(400, 'invalid_request_key')
  const { data: mode, error: modeError } = await ctx.supabase.from('order_tracking_modes')
    .select('tracking_mode').eq('account_id', ctx.accountId).eq('order_id', orderId).maybeSingle()
  if (modeError) return fail(503, 'tracking_mode_unavailable')
  if (mode?.tracking_mode !== 'manual') return fail(409, 'manual_mode_required')

  // Resolve document with caller RLS. Never trust client-provided URLs or paths.
  const { data: doc, error: docError } = await ctx.supabase.from('order_manual_carrier_documents')
    .select('id, storage_path, mime_type, original_filename')
    .eq('account_id', ctx.accountId).eq('order_id', orderId).eq('id', documentId).maybeSingle()
  if (docError) return fail(503, 'document_unavailable')
  if (!doc) return fail(404, 'document_not_found')
  // FIX-02: a withdrawn receipt is never sent (the database enforces the same rule).
  const { data: withdrawn, error: withdrawnError } = await ctx.supabase
    .from('order_manual_carrier_document_withdrawals').select('id')
    .eq('account_id', ctx.accountId).eq('document_id', documentId).maybeSingle()
  if (withdrawnError) return fail(503, 'document_unavailable')
  if (withdrawn) return fail(409, 'document_withdrawn')
  const messageType = doc.mime_type === 'application/pdf' ? 'document' : 'image'
  if (messageType === 'image' && !['image/jpeg','image/png','image/webp'].includes(doc.mime_type)) {
    return fail(415, 'invalid_document_type')
  }

  // Transport receipt templates are opt-in; never re-use a Shalom or payment
  // template and never fall back to an ordinary media send when unavailable.
  // Must be the exact, separately approved template configured for this release.
  const configuredName = process.env.WACRM_MANUAL_CARRIER_RECEIPT_TEMPLATE_NAME?.trim()
  const configuredLanguage = process.env.WACRM_MANUAL_CARRIER_RECEIPT_TEMPLATE_LANGUAGE?.trim()
  if (!configuredName || !configuredLanguage) return fail(409, 'transport_template_not_configured')
  const resolved = await resolveTemplateRow(admin, ctx.accountId, configuredName, configuredLanguage)
  if (resolved.malformed) return fail(409, 'transport_template_invalid')
  const template = resolved.row
  if (!template || String(template.status ?? '').toUpperCase() !== 'APPROVED' ||
      template.language?.toLowerCase() !== configuredLanguage.toLowerCase()) {
    return fail(409, 'transport_template_not_approved')
  }
  if (String(template.header_type ?? '').toLowerCase() !== messageType ||
      extractVariableIndices(template.body_text).length !== 0 ||
      (template.header_content && extractVariableIndices(template.header_content).length > 0) ||
      (Array.isArray(template.buttons) && template.buttons.length > 0) ||
      manualCarrierTemplateHasShalomContent({
        name: template.name, bodyText: template.body_text,
        headerText: template.header_content, fields: [],
      })) {
    return fail(409, 'transport_template_incompatible')
  }

  const { data: prior, error: priorError } = await ctx.supabase.from('order_manual_carrier_receipt_dispatches')
    .select('id,status,document_id').eq('account_id', ctx.accountId)
    .eq('order_id', orderId).eq('request_key', requestKey).maybeSingle()
  if (priorError) return fail(503, 'dispatch_unavailable')
  if (prior) {
    if (prior.document_id !== documentId) return fail(409, 'request_key_conflict')
    if (prior.status === 'sent') return { ok: true, status: 200,
      body: { dispatch_id: prior.id, status: 'sent', replay: true } }
    if (['claimed','sending','uncertain'].includes(prior.status)) return fail(409, 'dispatch_open', { dispatch_id: prior.id })
  }

  const { data: order, error: orderError } = await ctx.supabase.from('order_confirmations')
    .select('conversation_id').eq('account_id', ctx.accountId).eq('id', orderId).maybeSingle()
  if (orderError) return fail(500, 'internal_error')
  if (!order?.conversation_id) return fail(409, 'order_without_conversation')
  try {
    await assertConversationOperationalAccess(ctx.supabase, ctx.accountId, order.conversation_id)
  } catch (err) {
    return err instanceof ForbiddenError ? fail(403, 'conversation_forbidden') : fail(500, 'access_check_failed')
  }

  // Preflight Storage while the dispatch is not claimed: no provider call and
  // no document exposure to the browser.
  const { data: signed, error: signedError } = await admin.storage.from(ORDER_DOCS_BUCKET)
    .createSignedUrl(doc.storage_path, 600)
  if (signedError || !signed?.signedUrl) return fail(502, 'document_link_failed')

  const { data: claimRaw, error: claimError } = await admin.rpc('claim_manual_carrier_receipt_send', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId,
    p_document: documentId, p_key: requestKey,
  })
  if (claimError) return fail(500, 'dispatch_claim_failed')
  const claim = (claimRaw ?? {}) as {ok?:boolean; replay?:boolean;dispatch_id?:string;reason?:string}
  if (!claim.ok || !claim.dispatch_id) return fail(409, claim.reason ?? 'dispatch_rejected')
  if (claim.replay) return { ok:true,status:200,body:{dispatch_id:claim.dispatch_id,status:'sent',replay:true} }

  const { data: marked, error: markError } = await admin.rpc('mark_manual_carrier_receipt_sending', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_dispatch: claim.dispatch_id,
  })
  if (markError || (marked as {ok?:boolean}|null)?.ok !== true) {
    return fail(409, 'dispatch_mark_failed', { dispatch_id: claim.dispatch_id })
  }

  let result: SendMessageResult
  try {
    result = await sendMessage(ctx.supabase, ctx.accountId, {
      conversationId: order.conversation_id,
      messageType: 'template',
      templateName: template.name,
      templateLanguage: resolved.language,
      templateParams: [],
      templateMessageParams: { headerMediaUrl: signed.signedUrl, body: [] },
      origin: 'manual_reply',
      actor: { userId: ctx.userId },
      senderId: ctx.userId,
      markConversationRead: false,
    })
  } catch (err) {
    const classified = classifySendError(err)
    const { data: recorded, error } = await admin.rpc('finish_manual_carrier_receipt_send', {
      p_account: ctx.accountId, p_actor: ctx.userId, p_dispatch: claim.dispatch_id,
      p_outcome: classified.outcome, p_wamid: null, p_message_id: null,
      p_error_code: classified.code,
    })
    if (error || (recorded as {ok?:boolean}|null)?.ok !== true) {
      return fail(409, 'dispatch_record_uncertain', {dispatch_id:claim.dispatch_id})
    }
    return fail(classified.outcome === 'uncertain' ? 409 : 502,
      classified.outcome === 'uncertain' ? 'send_uncertain' : 'send_failed',
      {dispatch_id:claim.dispatch_id})
  }
  const {data: finished,error: finishError} = await admin.rpc('finish_manual_carrier_receipt_send', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_dispatch: claim.dispatch_id,
    p_outcome:'sent', p_wamid:result.whatsappMessageId, p_message_id:result.messageId,
    p_error_code:null,
  })
  if (finishError || (finished as {ok?:boolean}|null)?.ok !== true) {
    return fail(409, 'dispatch_record_uncertain', {dispatch_id:claim.dispatch_id})
  }
  return {ok:true,status:200,body:{dispatch_id:claim.dispatch_id,status:'sent'}}
}
