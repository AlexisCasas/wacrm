import { randomUUID } from 'node:crypto'

import type { SupabaseClient } from '@supabase/supabase-js'

import { ForbiddenError } from '@/lib/auth/account'
import { assertConversationOperationalAccess } from '@/lib/conversations/operational-access'
import { CONFIRMED_ITEM_COLUMNS, CONFIRMED_ORDER_COLUMNS, toOrder } from '@/lib/orders/confirmed-orders'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { ORDER_DOCS_BUCKET, REQUEST_KEY_PATTERN, SIGNED_URL_TTL_SECONDS } from '@/lib/orders/logistics/constants'
import { fail, mapRpcError, type ServiceResult } from '@/lib/orders/logistics/documents'
import { buildDocumentPath, isUuid, safeFileName, sha256Hex, sniffMime } from '@/lib/orders/logistics/files'
import { classifySendError, type SendMessageFn } from '@/lib/orders/logistics/packaging'
import {
  PACKAGING_PHOTO_MAX_BYTES,
  type PackagingNoticeAttempt,
  type PackagingNoticeAttemptState,
  type PackagingNoticeView,
} from '@/lib/orders/logistics/packaging-notice-shared'
import { buildTemplateBodyParams } from '@/lib/orders/logistics/template-params'
import { resolveTemplateRow } from '@/lib/whatsapp/template-body'
import { extractVariableIndices } from '@/lib/whatsapp/template-validators'
import { sendMessageToConversation, type SendMessageResult } from '@/lib/whatsapp/send-message'

// "Embalaje": the OPTIONAL photo of the parcel of a new Shalom order, sent to the customer. The rules (switch, cut-off, Shalom, voucher,
// cancellation, one live send per order) live in the database (20270221000000_shalom_packaging_notice); this file validates the file, the template
// and the caller's access to the conversation, and runs the send. Nothing here touches the order's logistics status, and the send leaves the chat's
// unread counter, its attention note and its running flows as they were.

const HEADER_URL_TTL_SECONDS = 600
const PHOTO_FOLDER = 'evidence'
const STALE_MS = 5 * 60 * 1000

type Ctx = Pick<LogisticsCaller, 'supabase' | 'userId' | 'accountId'>

/**
 * JPG or PNG as WhatsApp accepts them in an image header (8 bit, RGB / RGBA), read from the bytes: the declared type and the name are never trusted.
 * A file that only starts like an image (no frame header / no IHDR) is refused.
 */
export function inspectPhoto(bytes: Uint8Array): 'image/jpeg' | 'image/png' | null {
  const mime = sniffMime(bytes)
  const u16 = (at: number) => (bytes[at] << 8) | bytes[at + 1]
  const u32 = (at: number) => u16(at) * 0x10000 + u16(at + 2)
  if (mime === 'image/png') {
    if (bytes.length < 45 || u32(8) !== 13 || String.fromCharCode(...bytes.subarray(12, 16)) !== 'IHDR') return null
    const [depth, color] = [bytes[24], bytes[25]]
    const tail = String.fromCharCode(...bytes.subarray(bytes.length - 8, bytes.length - 4))
    return u32(16) > 0 && u32(20) > 0 && depth === 8 && (color === 2 || color === 6) && tail === 'IEND' ? mime : null
  }
  if (mime === 'image/jpeg') {
    let at = 2
    while (at + 9 < bytes.length) {
      if (bytes[at] !== 0xff) return null
      const marker = bytes[at + 1]
      if (marker === 0xff) {
        at += 1
        continue
      }
      // start-of-frame: C0-CF except the tables C4, C8, CC
      if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
        const [precision, height, width, components] = [bytes[at + 4], u16(at + 5), u16(at + 7), bytes[at + 9]]
        return precision === 8 && height > 0 && width > 0 && components === 3 ? mime : null
      }
      if (marker === 0xda || marker === 0xd9) return null
      at += 2 + u16(at + 2)
    }
  }
  return null
}

interface Settings {
  packaging_notice_template_name: string
  packaging_notice_template_language: string
  packaging_notice_template_params: unknown[]
}

interface TemplateRow {
  body_text: string
  header_type?: string | null
  status?: string | null
  category?: string | null
}

/** The new template of the account, or why it cannot be used yet. It is never the packaging template of the previous flow. */
async function readTemplate(admin: SupabaseClient, accountId: string) {
  const { data, error } = await admin
    .from('order_logistics_settings')
    .select('packaging_notice_template_name, packaging_notice_template_language, packaging_notice_template_params')
    .eq('account_id', accountId)
    .maybeSingle()
  if (error || !data) return { problem: 'template_not_configured' } as const
  const cfg = data as Settings
  const resolved = await resolveTemplateRow(admin, accountId, cfg.packaging_notice_template_name, cfg.packaging_notice_template_language)
  if (resolved.malformed) return { problem: 'template_malformed' } as const
  const row = resolved.row as TemplateRow | null
  if (!row || resolved.language !== cfg.packaging_notice_template_language) return { problem: 'template_not_found' } as const
  if (String(row.status ?? '').toUpperCase() !== 'APPROVED') return { problem: 'template_not_approved' } as const
  if (String(row.category ?? '').toLowerCase() !== 'utility') return { problem: 'template_category' } as const
  if (row.header_type !== 'image') return { problem: 'template_header_unsupported' } as const
  if (extractVariableIndices(row.body_text).length !== cfg.packaging_notice_template_params.length) return { problem: 'template_params_mismatch' } as const
  return { problem: null, cfg, language: resolved.language }
}

interface NoticeRow {
  id: string
  attempt: number
  status: 'claimed' | 'sending' | 'accepted' | 'failed' | 'uncertain' | 'undelivered'
  error_code: string | null
  message_row_id: string | null
  wamid?: string | null
  resolution: string | null
  actor_name: string
  resolved_by_name: string | null
  claimed_at: string
  sending_at: string | null
}

/** The state a person sees: what WE know (the ledger) crossed with what Meta reported later about the message. */
export function attemptState(row: NoticeRow, messageStatus: string | null, now = Date.now()): PackagingNoticeAttemptState {
  const stale = (iso: string | null) => iso !== null && now - Date.parse(iso) > STALE_MS
  switch (row.status) {
    case 'claimed':
      return stale(row.claimed_at) ? 'failed' : 'sending'
    case 'sending':
      return stale(row.sending_at) ? 'uncertain' : 'sending'
    case 'undelivered':
      return 'not_delivered'
    case 'accepted':
      if (messageStatus === 'failed') return 'not_delivered'
      if (messageStatus === 'delivered' || messageStatus === 'read') return 'delivered'
      return row.resolution === 'confirmed_sent' ? 'confirmed_by_person' : 'accepted'
    default:
      return row.status
  }
}

async function orderConversation(admin: SupabaseClient, accountId: string, orderId: string): Promise<{ found: boolean; conversationId: string | null; error: boolean }> {
  const { data, error } = await admin.from('order_confirmations').select('conversation_id').eq('account_id', accountId).eq('id', orderId).maybeSingle()
  return { found: Boolean(data), conversationId: (data as { conversation_id: string | null } | null)?.conversation_id ?? null, error: Boolean(error) }
}

/** Order of THIS account and, when it has a chat, a caller whose operational area may work it. */
async function guardOrder(ctx: Ctx, admin: SupabaseClient, orderId: string): Promise<{ status: number; error: string } | null> {
  const order = await orderConversation(admin, ctx.accountId, orderId)
  if (order.error) return { status: 500, error: 'internal_error' }
  if (!order.found) return { status: 404, error: 'not_found' }
  if (!order.conversationId) return { status: 409, error: 'order_without_conversation' }
  try {
    await assertConversationOperationalAccess(ctx.supabase, ctx.accountId, order.conversationId)
  } catch (error) {
    if (error instanceof ForbiddenError) return { status: 403, error: 'conversation_forbidden' }
    return { status: 500, error: 'access_check_failed' }
  }
  return null
}

export async function getPackagingNotice(ctx: Ctx, admin: SupabaseClient, orderId: string): Promise<ServiceResult<PackagingNoticeView>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  const denied = await guardOrder(ctx, admin, orderId)
  // Without a chat or without access there is simply no section.
  if (denied && (denied.error === 'order_without_conversation' || denied.error === 'conversation_forbidden')) {
    return { ok: true, status: 200, body: { visible: false } }
  }
  if (denied) return fail(denied.status, denied.error)

  const { data: state, error: stateError } = await admin.rpc('packaging_notice_state', { p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId })
  if (stateError) return mapRpcError(stateError)
  const { scope, refusal } = (state ?? {}) as { scope?: string | null; refusal?: string | null }
  // Out of scope (old order, other agency, not activated): the screen stays exactly as it was. History of an order moved away is kept in the database.
  if (scope !== null) return { ok: true, status: 200, body: { visible: false } }

  const [photos, notices] = await Promise.all([
    admin.from('order_packaging_photos').select('id, storage_path, uploaded_by_name, created_at').eq('account_id', ctx.accountId).eq('order_id', orderId).eq('status', 'active').maybeSingle(),
    admin.from('order_packaging_notices').select('id, attempt, status, error_code, message_row_id, wamid, resolution, actor_name, resolved_by_name, claimed_at, sending_at').eq('account_id', ctx.accountId).eq('order_id', orderId).order('attempt', { ascending: false }).limit(20),
  ])
  if (photos.error || notices.error) return fail(500, 'internal_error')
  const rows = (notices.data ?? []) as NoticeRow[]
  const messageIds = rows.map((r) => r.message_row_id).filter((id): id is string => Boolean(id))
  const statuses = new Map<string, string>()
  if (messageIds.length > 0) {
    const { data, error } = await admin.from('messages').select('id, status').in('id', messageIds)
    if (error) return fail(500, 'internal_error')
    for (const m of (data ?? []) as Array<{ id: string; status: string }>) statuses.set(m.id, m.status)
  }
  // Failures Meta reported before the message was saved: the message still says `sent`.
  const wamids = rows.map((r) => r.wamid).filter((id): id is string => Boolean(id))
  const failedWamids = new Set<string>()
  if (wamids.length > 0) {
    const { data, error } = await admin.from('order_packaging_delivery_failures').select('wamid').eq('account_id', ctx.accountId).in('wamid', wamids)
    if (error) return fail(500, 'internal_error')
    for (const f of (data ?? []) as Array<{ wamid: string }>) failedWamids.add(f.wamid)
  }
  const attempts: PackagingNoticeAttempt[] = rows.map((r) => ({
    id: r.id,
    attempt: r.attempt,
    state: attemptState(r, r.wamid && failedWamids.has(r.wamid) ? 'failed' : r.message_row_id ? (statuses.get(r.message_row_id) ?? null) : null),
    error_code: r.error_code,
    actor_name: r.actor_name,
    resolved_by_name: r.resolved_by_name,
    created_at: r.claimed_at,
  }))
  // Paused with nothing recorded: there is nothing to show.
  const photo = photos.data as { id: string; storage_path: string; uploaded_by_name: string; created_at: string } | null
  if (refusal === 'feature_paused' && !photo && attempts.length === 0) return { ok: true, status: 200, body: { visible: false } }

  let photoView: Extract<PackagingNoticeView, { visible: true }>['photo'] = null
  if (photo) {
    const { data: signed } = await admin.storage.from(ORDER_DOCS_BUCKET).createSignedUrl(photo.storage_path, SIGNED_URL_TTL_SECONDS)
    photoView = { url: signed?.signedUrl ?? null, uploaded_by_name: photo.uploaded_by_name, created_at: photo.created_at }
  }
  const template = await readTemplate(admin, ctx.accountId)
  const blocked = attempts.some((a) => a.state === 'sending' || a.state === 'uncertain' || a.state === 'accepted' || a.state === 'delivered' || a.state === 'confirmed_by_person')
  return {
    ok: true,
    status: 200,
    body: {
      visible: true,
      refusal: refusal ?? null,
      template_problem: template.problem,
      can_upload: !refusal && !blocked,
      can_send: !refusal && !blocked && !template.problem && photo !== null,
      photo: photoView,
      attempts,
    },
  }
}

export async function uploadPackagingPhoto(
  ctx: Ctx,
  admin: SupabaseClient,
  orderId: string,
  input: { fileName: string; bytes: Uint8Array; requestKey: unknown },
  newId: () => string = randomUUID,
): Promise<ServiceResult<{ photo_id: string; created: boolean }>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  if (typeof input.requestKey !== 'string' || !REQUEST_KEY_PATTERN.test(input.requestKey)) return fail(400, 'invalid_request_key')
  if (input.bytes.byteLength === 0) return fail(400, 'empty_file')
  if (input.bytes.byteLength > PACKAGING_PHOTO_MAX_BYTES) return fail(413, 'photo_too_large', { max_bytes: PACKAGING_PHOTO_MAX_BYTES })
  const mime = inspectPhoto(input.bytes)
  if (!mime) return fail(415, 'unsupported_photo')
  const denied = await guardOrder(ctx, admin, orderId)
  if (denied) return fail(denied.status, denied.error)

  // Refuse before storing anything; the database checks again when it registers the row.
  const { data: state, error: stateError } = await admin.rpc('packaging_notice_state', { p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId })
  if (stateError) return mapRpcError(stateError)
  const refusal = (state as { refusal?: string | null } | null)?.refusal
  if (refusal) return fail(409, refusal)

  const photoId = newId()
  const path = buildDocumentPath({ accountId: ctx.accountId, orderId, folder: PHOTO_FOLDER, documentId: photoId, fileName: safeFileName(input.fileName, mime) })
  const { error: uploadError } = await admin.storage.from(ORDER_DOCS_BUCKET).upload(path, input.bytes, { contentType: mime, upsert: false })
  if (uploadError) return fail(502, 'storage_failed')
  const drop = async () => {
    try {
      await admin.storage.from(ORDER_DOCS_BUCKET).remove([path])
    } catch {
      // a private orphan with no row pointing at it is harmless
    }
  }
  const { data, error } = await admin.rpc('register_packaging_photo', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_order: orderId,
    p_id: photoId,
    p_request_key: input.requestKey,
    p_storage_path: path,
    p_mime: mime,
    p_size: input.bytes.byteLength,
    p_hash: sha256Hex(input.bytes),
  })
  if (error) {
    await drop()
    return mapRpcError(error)
  }
  const out = (data ?? {}) as { ok?: boolean; created?: boolean; photo_id?: string; reason?: string }
  if (out.ok !== true || !out.photo_id) {
    await drop()
    return fail(409, out.reason ?? 'rejected')
  }
  if (out.created === false) await drop()
  return { ok: true, status: out.created === false ? 200 : 201, body: { photo_id: out.photo_id, created: out.created !== false } }
}

export interface PackagingNoticeSendBody {
  status: 'accepted'
  replay?: boolean
}

export async function sendPackagingNotice(
  ctx: Ctx,
  admin: SupabaseClient,
  orderId: string,
  requestKey: unknown,
  deps: { sendMessage?: SendMessageFn } = {},
): Promise<ServiceResult<PackagingNoticeSendBody>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  if (typeof requestKey !== 'string' || !REQUEST_KEY_PATTERN.test(requestKey)) return fail(400, 'invalid_request_key')
  const denied = await guardOrder(ctx, admin, orderId)
  if (denied) return fail(denied.status, denied.error)
  const sendMessage = deps.sendMessage ?? sendMessageToConversation

  // ---- nothing is claimed while the template or the order data are not usable ----
  const template = await readTemplate(admin, ctx.accountId)
  if (template.problem !== null) return fail(409, template.problem)
  const { data: orderRow, error: orderError } = await admin.from('order_confirmations').select(`${CONFIRMED_ORDER_COLUMNS}, dni`).eq('account_id', ctx.accountId).eq('id', orderId).maybeSingle()
  if (orderError) return fail(500, 'internal_error')
  if (!orderRow) return fail(404, 'not_found')
  const { data: itemRows, error: itemsError } = await admin.from('order_confirmation_items').select(CONFIRMED_ITEM_COLUMNS).eq('account_id', ctx.accountId).eq('order_id', orderId).order('line_number', { ascending: true })
  if (itemsError) return fail(500, 'internal_error')
  const order = toOrder(orderRow as unknown as Parameters<typeof toOrder>[0], (itemRows ?? []) as unknown as Parameters<typeof toOrder>[1])
  const built = buildTemplateBodyParams(
    { customer_name: order.customer_name, product_summary: order.product_summary, quantity: order.quantity, total: order.total, destination: order.destination, seller_name: order.seller_name, dni: (orderRow as unknown as { dni: string | null }).dni },
    template.cfg.packaging_notice_template_params,
  )
  if (!built.ok) return fail(409, built.error)

  const templateName = template.cfg.packaging_notice_template_name
  const { data: claim, error: claimError } = await admin.rpc('begin_packaging_notice', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_order: orderId,
    p_request_key: requestKey,
    p_template_name: templateName,
    p_template_language: template.language,
  })
  if (claimError) return mapRpcError(claimError)
  const began = (claim ?? {}) as { ok?: boolean; replay?: boolean; notice_id?: string; conversation_id?: string; storage_path?: string; reason?: string }
  if (began.ok !== true) return fail(409, began.reason ?? 'rejected')
  if (began.replay) return { ok: true, status: 200, body: { status: 'accepted', replay: true } }
  const noticeId = began.notice_id as string

  const finish = async (outcome: 'accepted' | 'failed' | 'uncertain', extra: { messageRowId?: string; wamid?: string; code?: string } = {}) => {
    const args = {
      p_account: ctx.accountId,
      p_actor: ctx.userId,
      p_notice: noticeId,
      p_outcome: outcome,
      p_message_row_id: extra.messageRowId ?? null,
      p_wamid: extra.wamid ?? null,
      p_error_code: extra.code ?? null,
    }
    let result = await admin.rpc('finish_packaging_notice', args)
    if (result.error) result = await admin.rpc('finish_packaging_notice', args) // one retry: only the bookkeeping failed
    return result
  }
  const failedBeforeMeta = async (status: number, code: string): Promise<ServiceResult<PackagingNoticeSendBody>> => {
    const { error } = await finish('failed', { code })
    if (error) console.error('[packaging-notice] could not record a pre-send failure:', error.code)
    return fail(status, code)
  }

  const { data: signed, error: signError } = await admin.storage.from(ORDER_DOCS_BUCKET).createSignedUrl(began.storage_path as string, HEADER_URL_TTL_SECONDS)
  if (signError || !signed?.signedUrl) return failedBeforeMeta(502, 'storage_failed')

  const { data: marked, error: markError } = await admin.rpc('mark_packaging_notice_sending', { p_account: ctx.accountId, p_actor: ctx.userId, p_notice: noticeId })
  if (markError) return mapRpcError(markError)
  const go = marked as { ok?: boolean; reason?: string } | null
  if (go?.ok !== true) return fail(409, go?.reason ?? 'in_progress')

  let sent: SendMessageResult
  try {
    sent = await sendMessage(ctx.supabase, ctx.accountId, {
      conversationId: began.conversation_id as string,
      messageType: 'template',
      templateName,
      templateLanguage: template.language,
      templateParams: built.params,
      templateMessageParams: { body: built.params, headerMediaUrl: signed.signedUrl },
      origin: 'manual_reply',
      actor: { userId: ctx.userId },
      senderId: ctx.userId,
      preserveConversationState: true,
    })
  } catch (error) {
    const verdict = classifySendError(error)
    const { error: finishError } = await finish(verdict.outcome, { code: verdict.code })
    if (finishError) console.error('[packaging-notice] could not record the send outcome:', finishError.code)
    return fail(verdict.outcome === 'failed' ? 502 : 409, verdict.outcome === 'failed' ? 'send_failed' : 'send_uncertain')
  }

  const { data: done, error: doneError } = await finish('accepted', { messageRowId: sent.messageId, wamid: sent.whatsappMessageId })
  if (doneError || (done as { ok?: boolean } | null)?.ok !== true) {
    // The message IS in WhatsApp; the attempt stays `sending`, becomes `uncertain` by itself and is never re-sent without a person.
    console.error('[packaging-notice] sent but could not record it:', doneError?.code)
    return fail(500, 'dispatch_record_failed')
  }
  return { ok: true, status: 200, body: { status: 'accepted' } }
}

export async function resolvePackagingNotice(
  ctx: Ctx,
  admin: SupabaseClient,
  orderId: string,
  input: { noticeId: unknown; resolution: unknown },
): Promise<ServiceResult<{ changed: boolean }>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  if (!isUuid(input.noticeId)) return fail(400, 'invalid_dispatch_id')
  if (input.resolution !== 'confirmed_sent' && input.resolution !== 'confirmed_not_sent') return fail(400, 'invalid_resolution')
  const denied = await guardOrder(ctx, admin, orderId)
  if (denied) return fail(denied.status, denied.error)
  const { data, error } = await admin.rpc('resolve_packaging_notice', { p_account: ctx.accountId, p_actor: ctx.userId, p_order: orderId, p_notice: input.noticeId, p_resolution: input.resolution })
  if (error) return mapRpcError(error)
  const out = (data ?? {}) as { ok?: boolean; changed?: boolean; reason?: string }
  if (out.ok !== true) return fail(out.reason === 'not_found' ? 404 : 409, out.reason ?? 'rejected')
  return { ok: true, status: 200, body: { changed: out.changed !== false } }
}
