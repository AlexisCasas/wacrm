// Create, list, edit and cancel. Every operation first proves, with the CALLER's own client and the database's access rule,
// that the person may work the chat of the order today; only then are the server-only tables touched with the service role.
import type { SupabaseClient } from '@supabase/supabase-js'

import type { AccountContext } from '@/lib/auth/account'
import { assertConversationOperationalAccess } from '@/lib/conversations/operational-access'
import { isUuid } from '@/lib/orders/logistics/files'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isValidE164, sanitizePhoneForMeta } from '@/lib/whatsapp/phone-utils'
import { resolveOutboundTransport } from '@/lib/whatsapp/send-message'
import { acceptAudio } from './audio'
import { SCHEDULED_AUDIO_BUCKET } from './dispatcher'
import { MAX_AHEAD_MS, MAX_AUDIO_BYTES, MAX_BODY_LENGTH, MIN_LEAD_MS, type ScheduledMessagesPayload, type ScheduledMessageView, type ScheduledStatus } from './shared'
import { readLastInbound } from './window'

const TABLE = 'order_scheduled_messages'
const COLUMNS = 'id, order_id, conversation_id, kind, body, audio_path, audio_mime, audio_voice, audio_purged_at, send_at, status, reason, failure_detail, version, message_id, created_by_name'

type Caller = Pick<AccountContext, 'supabase' | 'accountId' | 'userId'>

interface Row {
  id: string
  order_id: string | null
  conversation_id: string
  kind: 'text' | 'audio'
  body: string | null
  audio_path: string | null
  audio_mime: string | null
  audio_voice: boolean
  audio_purged_at: string | null
  send_at: string
  status: ScheduledStatus
  reason: string | null
  failure_detail: string | null
  version: number
  message_id: string | null
  created_by_name: string
}

export interface ScheduleInput {
  sendAt: string
  body?: string | null
  audio?: Uint8Array | null
}

interface OrderChat {
  conversationId: string
  contact: { id: string; phone: string | null; blocked: boolean | null }
}

/** An order id (the message belongs to that order), or a chat for a message without one. */
export type ScheduleTarget = string | { conversationId: string }

async function resolveTarget(ctx: Caller, target: ScheduleTarget): Promise<ServiceResult<OrderChat>> {
  if (typeof target === 'string') return resolveOrderChat(ctx, target)
  if (!isUuid(target.conversationId)) return fail(400, 'invalid_conversation_id')
  return openChat(ctx, target.conversationId)
}

async function resolveOrderChat(ctx: Caller, orderId: string): Promise<ServiceResult<OrderChat>> {
  if (!isUuid(orderId)) return fail(400, 'invalid_order_id')
  const order = await ctx.supabase.from('order_confirmations').select('conversation_id, contact_id').eq('account_id', ctx.accountId).eq('id', orderId).maybeSingle()
  if (order.error) return fail(500, 'internal_error')
  if (!order.data) return fail(404, 'not_found')
  let conversationId = order.data.conversation_id as string | null
  if (!conversationId && order.data.contact_id) {
    const latest = await ctx.supabase.from('conversations').select('id').eq('account_id', ctx.accountId).eq('contact_id', order.data.contact_id)
      .order('created_at', { ascending: false }).limit(1)
    conversationId = (latest.data?.[0]?.id as string | undefined) ?? null
  }
  if (!conversationId) return fail(409, 'order_without_conversation')
  return openChat(ctx, conversationId)
}

async function openChat(ctx: Caller, conversationId: string): Promise<ServiceResult<OrderChat>> {
  // Throws 403 for an area that may not work this chat; the select below is also filtered by row-level security.
  await assertConversationOperationalAccess(ctx.supabase, ctx.accountId, conversationId)
  const chat = await ctx.supabase.from('conversations').select('contact:contacts(id, phone, blocked)').eq('account_id', ctx.accountId).eq('id', conversationId).maybeSingle()
  if (chat.error) return fail(500, 'internal_error')
  const contact = (chat.data as { contact?: OrderChat['contact'] } | null)?.contact
  if (!contact) return fail(404, 'not_found')
  return { ok: true, status: 200, body: { conversationId, contact } }
}

function hasPhone(contact: OrderChat['contact']): boolean {
  const phone = sanitizePhoneForMeta(contact.phone ?? '')
  return !!phone && isValidE164(phone)
}

/** Without a phone, only the database can say yes (active BSUID and the per-number switch). Any doubt is a no. */
async function blockedReason(admin: SupabaseClient, accountId: string, contact: OrderChat['contact']): Promise<ScheduledMessagesPayload['blocked']> {
  if (contact.blocked) return 'contact_blocked'
  if (hasPhone(contact)) return null
  if (resolveOutboundTransport(accountId) === 'manychat') return 'recipient_without_phone'
  const { data, error } = await admin.rpc('bsuid_scheduled_eligible', { p_account_id: accountId, p_contact_id: contact.id })
  if (error || data === 'no_active_bsuid') return 'recipient_without_phone'
  return data === 'ok' ? null : 'recipient_hidden_not_authorized'
}

/** The grant for a hidden-number contact: this person, this row, this version. */
async function authorizeHidden(admin: SupabaseClient, ctx: Caller, messageId: string, version: number): Promise<boolean> {
  const { data, error } = await admin.rpc('bsuid_scheduled_authorize', {
    p_account_id: ctx.accountId, p_message_id: messageId, p_user_id: ctx.userId, p_version: version,
  })
  if (error || data !== 'ok') console.warn('[scheduled-messages] hidden-number grant refused:', { id: messageId, reason: error?.code ?? data })
  return !error && data === 'ok'
}

async function isEnabled(admin: SupabaseClient, accountId: string): Promise<boolean> {
  const { data, error } = await admin.from('order_scheduled_message_settings').select('enabled').eq('account_id', accountId).maybeSingle()
  return !error && data?.enabled === true
}

export async function listScheduledMessages(ctx: Caller, admin: SupabaseClient, target: ScheduleTarget): Promise<ServiceResult<ScheduledMessagesPayload>> {
  const chat = await resolveTarget(ctx, target)
  if (!chat.ok) return chat
  const { conversationId, contact } = chat.body
  const enabled = await isEnabled(admin, ctx.accountId)
  // A chat shows everything pending for it, including what was prepared from its orders.
  const query = admin.from(TABLE).select(COLUMNS).eq('account_id', ctx.accountId).eq('conversation_id', conversationId)
  const rows = await (typeof target === 'string' ? query.eq('order_id', target) : query).order('send_at', { ascending: false }).limit(50)
  // Switched off and nothing to show (or the migration is not applied yet): the section stays hidden.
  if (rows.error) return enabled ? fail(500, 'internal_error') : { ok: true, status: 200, body: { enabled: false, messages: [], blocked: null, window_closes_at: null, order_cancelled: false } }
  const list = (rows.data ?? []) as Row[]

  // Accepted by WhatsApp is not delivered: a later failure reported by the status webhook is shown as not sent.
  const sentIds = list.filter((r) => r.status === 'sent' && r.message_id).map((r) => r.message_id!)
  const failures = new Map<string, number | null>()
  if (sentIds.length) {
    const delivery = await admin.from('messages').select('id, status, delivery_error_code').in('id', sentIds).eq('status', 'failed')
    for (const m of (delivery.data ?? []) as { id: string; delivery_error_code: number | null }[]) failures.set(m.id, m.delivery_error_code)
  }
  const orderIds = typeof target === 'string' ? [target] : list.flatMap((r) => (r.order_id && r.status === 'scheduled' ? [r.order_id] : []))
  const cancelled = orderIds.length ? await admin.from('order_cancellations').select('order_id').in('order_id', orderIds).limit(1) : { data: [] }
  let windowClosesAt: string | null = null
  try {
    const last = await readLastInbound(admin, ctx.accountId, contact.id)
    const closes = last ? Date.parse(last) + (24 * 60 - 5) * 60_000 : 0
    if (closes > Date.now()) windowClosesAt = new Date(closes).toISOString()
  } catch {
    // Unknown is shown as closed: the warning is the safe side. The dispatcher reads it again anyway.
  }

  const messages: ScheduledMessageView[] = list.map((r) => {
    const failed = r.message_id ? failures.has(r.message_id) : false
    return {
      id: r.id,
      kind: r.kind,
      body: r.body,
      voice: r.audio_voice,
      audio_available: r.kind === 'audio' && !r.audio_purged_at,
      send_at: r.send_at,
      status: failed ? 'not_sent' : r.status,
      reason: failed ? (failures.get(r.message_id!) === 131047 ? 'window_closed' : 'delivery_failed') : r.reason,
      failure_detail: r.failure_detail,
      version: r.version,
      created_by_name: r.created_by_name,
    }
  })
  return {
    ok: true,
    status: 200,
    body: { enabled, messages, blocked: await blockedReason(admin, ctx.accountId, contact), window_closes_at: windowClosesAt, order_cancelled: (cancelled.data?.length ?? 0) > 0 },
  }
}

function validSendAt(value: string): string | null {
  const ms = /T.*(Z|[+-]\d{2}:\d{2})$/.test(value) ? Date.parse(value) : NaN
  if (!Number.isFinite(ms) || ms < Date.now() + MIN_LEAD_MS || ms > Date.now() + MAX_AHEAD_MS) return null
  return new Date(ms).toISOString()
}

async function storeAudio(admin: SupabaseClient, accountId: string, input: Uint8Array) {
  if (input.length > MAX_AUDIO_BYTES) return fail(413, 'audio_too_large')
  const audio = acceptAudio(input)
  if (!audio) return fail(400, 'audio_format_not_supported')
  const path = `account-${accountId}/${crypto.randomUUID()}.${audio.extension}`
  const stored = await admin.storage.from(SCHEDULED_AUDIO_BUCKET).upload(path, audio.bytes, { contentType: audio.mime, upsert: false })
  if (stored.error) return fail(500, 'audio_upload_failed')
  return { ok: true as const, status: 200, body: { audio_path: path, audio_mime: audio.mime, audio_voice: audio.voice } }
}

const discard = (admin: SupabaseClient, path: string) => admin.storage.from(SCHEDULED_AUDIO_BUCKET).remove([path])

export async function createScheduledMessage(
  ctx: Caller, admin: SupabaseClient, target: ScheduleTarget, input: ScheduleInput & { requestKey: string },
): Promise<ServiceResult<{ id: string }>> {
  const chat = await resolveTarget(ctx, target)
  if (!chat.ok) return chat
  const orderId = typeof target === 'string' ? target : null
  if (!(await isEnabled(admin, ctx.accountId))) return fail(403, 'feature_disabled')
  const blocked = await blockedReason(admin, ctx.accountId, chat.body.contact)
  if (blocked) return fail(409, blocked)
  if (!isUuid(input.requestKey)) return fail(400, 'invalid_request_key')

  const hidden = !hasPhone(chat.body.contact)

  const repeated = async () => {
    const found = await admin.from(TABLE).select('id, order_id, conversation_id, status, version').eq('account_id', ctx.accountId).eq('request_key', input.requestKey).maybeSingle()
    if (!found.data || found.data.order_id !== orderId || found.data.conversation_id !== chat.body.conversationId) return null
    // A first attempt that stored the row but never got its grant is completed here, never reported as done without it.
    if (hidden && found.data.status === 'scheduled' && !(await authorizeHidden(admin, ctx, found.data.id as string, found.data.version as number))) {
      return fail(409, 'recipient_hidden_not_authorized')
    }
    return { ok: true as const, status: 200, body: { id: found.data.id as string } }
  }
  // The same submission again (double click, retried request) answers with what it already created.
  const existing = await repeated()
  if (existing) return existing

  const sendAt = validSendAt(input.sendAt)
  if (!sendAt) return fail(400, 'invalid_send_at')
  const body = input.body?.trim() || null
  if (Boolean(body) === Boolean(input.audio)) return fail(400, 'text_or_audio_required')
  if (body && body.length > MAX_BODY_LENGTH) return fail(400, 'body_too_long')

  let audio: { audio_path: string; audio_mime: string; audio_voice: boolean } | null = null
  if (input.audio) {
    const stored = await storeAudio(admin, ctx.accountId, input.audio)
    if (!stored.ok) return stored
    audio = stored.body
  }
  const profile = await ctx.supabase.from('profiles').select('full_name').eq('user_id', ctx.userId).maybeSingle()
  const inserted = await admin.from(TABLE).insert({
    account_id: ctx.accountId,
    order_id: orderId,
    contact_id: chat.body.contact.id,
    conversation_id: chat.body.conversationId,
    kind: audio ? 'audio' : 'text',
    body,
    ...audio,
    send_at: sendAt,
    next_attempt_at: sendAt,
    request_key: input.requestKey,
    created_by: ctx.userId,
    created_by_name: (profile.data?.full_name as string | undefined) ?? '',
    updated_by: ctx.userId,
  }).select('id').single()
  if (inserted.error) {
    if (audio) await discard(admin, audio.audio_path)
    if (inserted.error.code === '23505') return (await repeated()) ?? fail(409, 'duplicate_request')
    console.error('[scheduled-messages] create failed:', inserted.error.code)
    return fail(500, 'internal_error')
  }
  if (hidden && !(await authorizeHidden(admin, ctx, inserted.data.id as string, 1))) {
    // Nothing without a grant stays behind; its audio is queued for removal by the database.
    await admin.from(TABLE).delete().eq('account_id', ctx.accountId).eq('id', inserted.data.id as string).eq('status', 'scheduled')
    return fail(409, 'recipient_hidden_not_authorized')
  }
  return { ok: true, status: 201, body: { id: inserted.data.id as string } }
}

/** The row, after the same chat access check as everything else, on the chat the row will be sent to. */
async function loadOwned(ctx: Caller, admin: SupabaseClient, id: string): Promise<ServiceResult<Row>> {
  if (!isUuid(id)) return fail(400, 'invalid_id')
  const { data, error } = await admin.from(TABLE).select(COLUMNS).eq('account_id', ctx.accountId).eq('id', id).maybeSingle()
  if (error) return fail(500, 'internal_error')
  if (!data) return fail(404, 'not_found')
  const row = data as Row
  await assertConversationOperationalAccess(ctx.supabase, ctx.accountId, row.conversation_id)
  const chat = await ctx.supabase.from('conversations').select('id').eq('account_id', ctx.accountId).eq('id', row.conversation_id).maybeSingle()
  if (chat.error || !chat.data) return fail(404, 'not_found')
  return { ok: true, status: 200, body: row }
}

/** Changes a row only while it is still 'scheduled' and as the person saw it. A worker that claimed it first wins. */
async function changeScheduled(ctx: Caller, admin: SupabaseClient, id: string, version: number, patch: Record<string, unknown>): Promise<ServiceResult<{ id: string }>> {
  const { data, error } = await admin.from(TABLE)
    .update({ ...patch, version: version + 1, updated_by: ctx.userId, updated_at: new Date().toISOString() })
    .eq('account_id', ctx.accountId).eq('id', id).eq('status', 'scheduled').eq('version', version)
    .select('id')
  if (error) return fail(500, 'internal_error')
  return data?.length ? { ok: true, status: 200, body: { id } } : fail(409, 'not_editable')
}

export async function updateScheduledMessage(
  ctx: Caller, admin: SupabaseClient, id: string, input: ScheduleInput & { version: number },
): Promise<ServiceResult<{ id: string }>> {
  const owned = await loadOwned(ctx, admin, id)
  if (!owned.ok) return owned
  const row = owned.body
  if (!(await isEnabled(admin, ctx.accountId))) return fail(403, 'feature_disabled')
  if (row.status !== 'scheduled' || row.version !== input.version) return fail(409, 'not_editable')
  const sendAt = validSendAt(input.sendAt)
  if (!sendAt) return fail(400, 'invalid_send_at')
  // A hidden number needs a new grant for the new version, so it is checked before anything changes.
  const chat = await openChat(ctx, row.conversation_id)
  if (!chat.ok) return chat
  const hidden = !hasPhone(chat.body.contact)
  if (hidden) {
    const blocked = await blockedReason(admin, ctx.accountId, chat.body.contact)
    if (blocked) return fail(409, blocked)
  }
  const patch: Record<string, unknown> = { send_at: sendAt, next_attempt_at: sendAt, attempts: 0, reason: null, failure_detail: null }
  if (row.kind === 'text') {
    const body = input.body?.trim()
    if (!body || input.audio) return fail(400, 'text_or_audio_required')
    if (body.length > MAX_BODY_LENGTH) return fail(400, 'body_too_long')
    patch.body = body
  } else if (input.audio) {
    const stored = await storeAudio(admin, ctx.accountId, input.audio)
    if (!stored.ok) return stored
    Object.assign(patch, stored.body)
  }
  const changed = await changeScheduled(ctx, admin, id, input.version, patch)
  if (!changed.ok) {
    if (typeof patch.audio_path === 'string') await discard(admin, patch.audio_path)
    return changed
  }
  // Without the grant the edited message stays visible and cancellable, and the send check refuses it.
  if (hidden && !(await authorizeHidden(admin, ctx, id, input.version + 1))) return fail(409, 'recipient_hidden_not_authorized')
  return changed
}

export async function cancelScheduledMessage(ctx: Caller, admin: SupabaseClient, id: string, version: number): Promise<ServiceResult<{ id: string }>> {
  const owned = await loadOwned(ctx, admin, id)
  if (!owned.ok) return owned
  return changeScheduled(ctx, admin, id, version, { status: 'cancelled', finished_at: new Date().toISOString() })
}

export async function readScheduledAudio(ctx: Caller, admin: SupabaseClient, id: string): Promise<ServiceResult<{ bytes: ArrayBuffer; mime: string }>> {
  const owned = await loadOwned(ctx, admin, id)
  if (!owned.ok) return owned
  const row = owned.body
  if (row.kind !== 'audio' || !row.audio_path || row.audio_purged_at) return fail(404, 'audio_not_available')
  const file = await admin.storage.from(SCHEDULED_AUDIO_BUCKET).download(row.audio_path)
  if (file.error || !file.data) return fail(404, 'audio_not_available')
  return { ok: true, status: 200, body: { bytes: await file.data.arrayBuffer(), mime: row.audio_mime ?? 'audio/ogg' } }
}
