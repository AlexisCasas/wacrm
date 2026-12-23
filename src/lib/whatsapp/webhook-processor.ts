import { createClient } from '@supabase/supabase-js'
import { decrypt } from '@/lib/whatsapp/encryption'
import { getMediaUrl, downloadMedia } from '@/lib/whatsapp/meta-api'
import { mirrorInboundMedia } from '@/lib/whatsapp/mirror-inbound-media'
import { resolveInboundIdentity } from '@/lib/whatsapp/resolve-sender-identity'
import { resolveInboundContact } from '@/lib/contacts/resolve-identity'
import { pairContact } from '@/lib/whatsapp/pair-contact'
import { messageRef } from '@/lib/whatsapp/message-ref'
import { normalizeMetaStatus, parseMetaTimestamp } from '@/lib/whatsapp/message-status'
import { recordMetaDeliveryFailure } from '@/lib/whatsapp/delivery-failure'
import { normalizeMetaDeliveryFailure } from '@/lib/whatsapp/delivery-failure'
import { recordPackagingDeliveryFailure } from '@/lib/orders/logistics/packaging-delivery'
import { auditExternalEventHeld, externalEventsHeldForContact } from '@/lib/webhooks/pilot-hold'
import { isBsuidPilotEnabledWithScopes } from '@/lib/whatsapp/bsuid-pilot'
import { bsuidFlowScope, getDbPilotScopes } from '@/lib/whatsapp/bsuid-flow-auth'
import { hasPhone } from '@/lib/contacts/display'
import { describeShape, shapeLoggingActiveFor } from '@/lib/whatsapp/payload-shape'
import { findOrCreateConversation } from '@/lib/conversations/find-or-create'
import { reopenClosedConversation } from '@/lib/conversations/reopen'
import { runAutomationsForTrigger } from '@/lib/automations/engine'
import { dispatchInboundToFlows } from '@/lib/flows/engine'
import { dispatchInboundToAiReply } from '@/lib/ai/auto-reply'
import { dispatchWebhookEvent } from '@/lib/webhooks/deliver'
import { ledgerBegin, ledgerClaim, ledgerRun, ledgerSkipLegacy, type LedgerRun, type LedgerStep } from '@/lib/whatsapp/dispatch-ledger'
import { captureAdAttribution } from '@/lib/whatsapp/ad-attribution'
import { assignCampaignSeller } from '@/lib/meta-ads/campaign-seller'
import { recordAdClick } from '@/lib/whatsapp/ad-click-history'
import { captureMessagePricing } from '@/lib/whatsapp/message-pricing'
import type { AdReferral } from '@/lib/whatsapp/ad-referral'
import {
  handleTemplateWebhookChange,
  isTemplateWebhookField,
} from '@/lib/whatsapp/template-webhook'
import { processCallingWebhookChange, processCallPermissionReply } from '@/lib/whatsapp/calling-webhook-processor'
import { buildCallPermissionNotice, NOT_CALL_PERMISSION_NOTICE } from '@/lib/whatsapp/call-permission-notice'
import { isWhatsAppCallingPhoneEnabled } from '@/lib/whatsapp/calling-pilot'

export interface MetaWebhookPayload { entry?: WhatsAppWebhookEntry[] }

// Lazy-initialized to avoid build-time crash when env vars are missing
// eslint-disable-next-line @typescript-eslint/no-explicit-any
let _adminClient: any = null
function supabaseAdmin() {
  if (!_adminClient) {
    _adminClient = createClient(
      process.env.NEXT_PUBLIC_SUPABASE_URL!,
      process.env.SUPABASE_SERVICE_ROLE_KEY!
    )
  }
  return _adminClient
}

interface WhatsAppMessage {
  id: string
  /** Omitted when the sender enabled usernames and the phone cannot be shown (then `from_user_id` is the identity). */
  from?: string
  /** Sender's business-scoped user id (BSUID). */
  from_user_id?: string
  from_parent_user_id?: string
  /** System notices such as `user_changed_number` / `user_changed_user_id`. */
  system?: { type?: string; previous_user_id?: string; previous_parent_user_id?: string }
  timestamp: string
  type: string
  text?: { body: string }
  image?: { id: string; mime_type: string; caption?: string }
  video?: { id: string; mime_type: string; caption?: string }
  document?: { id: string; mime_type: string; filename?: string; caption?: string }
  audio?: { id: string; mime_type: string }
  sticker?: { id: string; mime_type: string }
  location?: { latitude: number; longitude: number; name?: string; address?: string }
  reaction?: { message_id: string; emoji: string }
  /**
   * Set when the customer taps a button or list row on an interactive
   * message we sent. `button_reply.id` / `list_reply.id` is whatever id
   * we put on the button/row when sending — the Flows engine uses this
   * to advance the per-contact run.
   */
  interactive?: {
    type: 'button_reply' | 'list_reply' | 'call_permission_reply'
    call_permission_reply?: { response?: string; response_source?: string }
    button_reply?: { id: string; title: string }
    list_reply?: { id: string; title: string; description?: string }
  }
  /**
   * Set when the customer taps a QUICK_REPLY button on a *template*
   * message — a broadcast, or any template send. Meta uses a different
   * envelope from `interactive` above: `type: 'button'`, the label in
   * `button.text`, and the payload configured on the template's button
   * in `button.payload` (Meta's own template editor doesn't ask for a
   * payload and mirrors the label into it).
   */
  button?: { text?: string; payload?: string }
  /** Present when the customer swipe-replies to one of our messages. */
  context?: { id: string }
  /** Click-to-WhatsApp ad that opened the conversation (see lib/whatsapp/ad-referral.ts). Only on the first message of an ad click. */
  referral?: AdReferral
}

/** Every field is optional in Meta's contract: a user with a username has no `wa_id`, and no profile at all is possible. */
interface WhatsAppWebhookContact {
  profile?: { name?: string; username?: string }
  wa_id?: string
  user_id?: string
  parent_user_id?: string
}

interface WhatsAppWebhookStatus {
  id: string
  status: string
  timestamp: string
  /** Omitted when the message went to a BSUID and the phone cannot be shown. */
  recipient_id?: string
  recipient_user_id?: string
  /** Billing of the message (only on `sent` and one of `delivered` / `read`). `type` "free_entry_point" = free inside an open ad (FEP) window. */
  pricing?: { billable?: boolean; pricing_model?: string; type?: string; category?: string; subtype?: string }
  /** Conversation of the message. `expiration_timestamp` (unix seconds, string) only on `sent`; from API v24.0 the object is omitted unless it is an FEP one. */
  conversation?: { id?: string; expiration_timestamp?: string; origin?: { type?: string } }
  /** Meta's failure metadata; raw error messages and error_data are intentionally not retained. */
  errors?: unknown
}

interface WhatsAppWebhookEntry {
  id: string
  changes: Array<{
    value: {
      messaging_product: string
      metadata: {
        display_phone_number: string
        phone_number_id: string
      }
      contacts?: WhatsAppWebhookContact[]
      messages?: WhatsAppMessage[]
      statuses?: WhatsAppWebhookStatus[]
    }
    field: string
  }>
}


export async function processWebhook(body: MetaWebhookPayload) {
  if (!body.entry) return

  for (const entry of body.entry) {
    for (const change of entry.changes) {
      // Calling events are a separate payload family. They must never fall through
      // to message-status handling (call IDs are not message IDs).
      if (change.field === 'calls') {
        // Dark release must fail closed even if a Meta subscription is
        // mistakenly enabled. The messages webhook remains unaffected.
        // On pilot activation, accept events only from the allowlisted
        // business number; never trust a client-provided phone number.
        if (isWhatsAppCallingPhoneEnabled(change.value?.metadata?.phone_number_id)) {
          await processCallingWebhookChange(supabaseAdmin(), { field: change.field, value: change.value })
        }
        continue
      }

      // Template-lifecycle events (status / quality / components
      // updates from Meta) come in on a different change.field and
      // have a different value shape — route them through the
      // dedicated handler. Skip the messaging branches below so we
      // don't try to read message-shaped fields off a template event.
      if (isTemplateWebhookField(change.field)) {
        await handleTemplateWebhookChange(
          { field: change.field, value: change.value as unknown },
          supabaseAdmin(),
        )
        continue
      }

      const value = change.value
      // Temporary, default-off diagnostic (see payload-shape.ts): key names and value types only.
      if (shapeLoggingActiveFor(value?.metadata?.phone_number_id)) {
        console.log('[webhook] payload shape', JSON.stringify({ field: change.field, shape: describeShape(value) }))
      }

      // Handle status updates. The account is derived from the business number named in the signed payload (exactly like inbound
      // messages below) and EVERY write is scoped to it: `messages.message_id` is not unique across accounts.
      if (value.statuses?.length) {
        const statusAccountId = await resolveStatusAccountId(value.metadata?.phone_number_id)
        if (statusAccountId) {
          for (const status of value.statuses) {
            await handleStatusUpdate(status, statusAccountId)
          }
        }
      }

      // Handle incoming messages
      if (!value.messages) continue
      const contacts = value.contacts ?? []

      const phoneNumberId = value.metadata.phone_number_id

      // Find user's config by phone_number_id. `.single()` returns
      // PGRST116 for both 0 rows AND ≥2 rows — distinguish them so
      // operators see the real cause in logs. ≥2 rows shouldn't happen
      // post-migration 013 (UNIQUE constraint), but a row created
      // before the constraint, or a race, would still surface here.
      const { data: configRows, error: configError } = await supabaseAdmin()
        .from('whatsapp_config')
        .select('*')
        .eq('phone_number_id', phoneNumberId)

      if (configError) {
        console.error('[webhook] inbound config lookup failed', { code: configError.code ?? 'unknown' })
        throw new Error('inbound_config_lookup_failed')
      }

      if (!configRows || configRows.length === 0) {
        console.error('No config found for phone_number_id:', phoneNumberId)
        continue
      }

      if (configRows.length > 1) {
        console.error(
          `Multiple configs (${configRows.length}) found for phone_number_id:`,
          phoneNumberId,
          '— inbound message dropped. Resolve duplicates so each number maps to a single account.',
          'configs:', configRows.length
        )
        throw new Error('ambiguous_inbound_config')
      }

      const config = configRows[0]

      const decryptedAccessToken = decrypt(config.access_token)

      for (let i = 0; i < value.messages.length; i++) {
        const message = value.messages[i]
        const contact = pairContact(message, contacts, i)

        // Permission replies arrive on the existing messages webhook. Persist them
        // independently of ordinary message dispatch, using the tenant config resolved above.
        if (isWhatsAppCallingPhoneEnabled(phoneNumberId)) {
          await processCallPermissionReply(supabaseAdmin(), config, message)
        }

        await processMessage(
          message,
          contact,
          // Tenancy — drives every contact / conversation lookup
          // and the engines' active-row dispatch.
          config.account_id,
          // Audit / sender-of-record — used as the user_id on row
          // inserts that need it for NOT NULL FK compliance. Always
          // the admin who saved the WhatsApp config.
          config.user_id,
          decryptedAccessToken,
          // Default ON: the column is NOT NULL DEFAULT TRUE, but a row
          // read before migration 039 lands would have it undefined,
          // and losing attachments is the failure mode worth avoiding.
          config.mirror_inbound_media !== false,
          phoneNumberId,
          // BSUID switch scope: the config row's WABA and the envelope's own id (see bsuid-pilot.ts).
          config.waba_id ?? null,
          entry.id
        )
      }
    }
  }
}

/**
 * Which account owns the business number a status event is about. Same rule as the inbound branch: `whatsapp_config.phone_number_id` is
 * UNIQUE, so exactly one row is expected; zero or several mean the event cannot be attributed and NOTHING is written or notified.
 * Never logs a customer identifier (only the business number id, as the inbound branch already does).
 */
async function resolveStatusAccountId(phoneNumberId: unknown): Promise<string | null> {
  if (typeof phoneNumberId !== 'string' || phoneNumberId === '') {
    console.error('[webhook] status event not applied: payload carries no phone_number_id')
    return null
  }
  const { data: rows, error } = await supabaseAdmin()
    .from('whatsapp_config')
    .select('account_id')
    .eq('phone_number_id', phoneNumberId)
  if (error) {
    console.error('[webhook] status account lookup failed', { code: error.code ?? 'unknown' })
    throw new Error('status_account_lookup_failed')
  }
  if (!rows || rows.length === 0) {
    console.error('[webhook] status event not applied: no whatsapp_config for phone_number_id', { phone_number_id: phoneNumberId })
    return null
  }
  if (rows.length > 1) {
    console.error('[webhook] status event not applied: phone_number_id is claimed by more than one account', {
      phone_number_id: phoneNumberId,
      configs: rows.length,
    })
    return null
  }
  return (rows[0] as { account_id: string }).account_id
}

interface AppliedMessageStatus {
  r_message_id: string
  r_conversation_id: string
  r_contact_id: string | null
  r_previous_status: string | null
  r_new_status: string
}

/**
 * Apply one Meta status event. The write is a single database call (`apply_whatsapp_message_status`, migration 20261108000000) that is
 *   - scoped to `accountId` (messages through their conversation, broadcast recipients through their broadcast),
 *   - forward-only and atomic (a late, replayed or concurrent event can never move a status backwards; `failed` only from the early states
 *     and terminal afterwards), and
 *   - applied to outbound rows only.
 * External subscribers are notified only for rows that really changed, always on `accountId`.
 */
async function handleStatusUpdate(status: WhatsAppWebhookStatus, accountId: string) {
  // Free-entry-point evidence (additive, best effort, never throws): independent of the status handling below.
  await captureMessagePricing(supabaseAdmin(), accountId, status)

  const normalized = normalizeMetaStatus(status.status)
  if (!normalized) {
    // e.g. a value Meta adds later. Ignored on purpose; the raw value is capped and printable-only.
    console.warn('[webhook] status event ignored: unsupported status', { status: String(status.status).replace(/[^\w.-]/g, '').slice(0, 24) })
    return
  }

  const { data, error } = await supabaseAdmin().rpc('apply_whatsapp_message_status', {
    p_account_id: accountId,
    p_wamid: status.id,
    p_status: normalized,
    p_event_at: parseMetaTimestamp(status.timestamp)?.toISOString() ?? null,
  })
  if (error) {
    // Deliberately NOT the whole error object: its `details` can echo a full message row (text, URLs).
    console.error('[webhook] status apply failed', { code: error.code ?? 'unknown', message_ref: messageRef(status.id) })
    throw new Error('status_apply_failed')
  }

  // Capture a bounded code/title for future failed STATUS webhooks (including idempotent replays).
  // This isolated best-effort RPC never changes the message status or blocks other webhook processing.
  if (normalized === 'failed') {
    await recordMetaDeliveryFailure(supabaseAdmin(), {
      accountId,
      wamid: status.id,
      errors: status.errors,
    })
  }

  for (const row of (data ?? []) as AppliedMessageStatus[]) {
    if (await externalEventsHeldForContact(supabaseAdmin(), accountId, row.r_contact_id ?? undefined)) {
      await auditExternalEventHeld(supabaseAdmin(), accountId, row.r_contact_id ?? undefined, 'message.status_updated')
      continue
    }
    await dispatchWebhookEvent(supabaseAdmin(), accountId, 'message.status_updated', {
      whatsapp_message_id: status.id,
      conversation_id: row.r_conversation_id,
      status: row.r_new_status,
    })
  }

  // Last on purpose: a retry of the delivery must not be able to skip anything above. The fact is stored whether or not a message matched, so it
  // does not matter whether the message is saved before or after this event.
  if (normalized === 'failed' && !(await recordPackagingDeliveryFailure(supabaseAdmin(), accountId, status.id, normalizeMetaDeliveryFailure(status.errors)?.code ?? null))) {
    throw new Error('packaging_failure_record_failed')
  }
}

/**
 * If an inbound message's sender is on a still-unreplied
 * broadcast_recipients row, flip it to `replied` so the reply count
 * advances on the parent broadcast.
 *
 * Runs on a best-effort basis — failures here must not break the
 * main inbound-message flow, so errors are swallowed with a log.
 */
async function flagBroadcastReplyIfAny(accountId: string, contactId: string) {
  try {
    // Most recent outbound broadcast in this account that hasn't
    // been replied to yet. Account-scoped so a shared inbox reply
    // marks the broadcast as replied regardless of which teammate
    // sent it.
    const { data: recs, error } = await supabaseAdmin()
      .from('broadcast_recipients')
      .select('id, status, broadcast_id, broadcasts!inner(account_id)')
      .eq('contact_id', contactId)
      .eq('broadcasts.account_id', accountId)
      .in('status', ['sent', 'delivered', 'read'])
      .order('created_at', { ascending: false })
      .limit(1)

    if (error || !recs || recs.length === 0) return

    const row = recs[0]
    const { error: updErr } = await supabaseAdmin()
      .from('broadcast_recipients')
      .update({ status: 'replied', replied_at: new Date().toISOString() })
      .eq('id', row.id)

    if (updErr) {
      console.error('Error marking broadcast recipient replied:', updErr)
    }
  } catch (err) {
    console.error('flagBroadcastReplyIfAny failed:', err)
  }
}

/**
 * Resolve a Meta-side message_id into the matching internal UUID, scoped
 * to one conversation. Returns null when we never received the parent
 * (e.g. a swipe-reply to a message older than this CRM install).
 */
async function lookupInternalIdByMetaId(
  metaId: string,
  conversationId: string
): Promise<string | null> {
  const { data, error } = await supabaseAdmin()
    .from('messages')
    .select('id')
    .eq('message_id', metaId)
    .eq('conversation_id', conversationId)
    .maybeSingle()
  if (error) {
    console.error('[webhook] lookupInternalIdByMetaId failed:', error.message)
    return null
  }
  return data?.id ?? null
}

/**
 * Persist an inbound reaction. WhatsApp reactions are not new messages —
 * they're per-(target, actor) state. We upsert / delete on
 * `message_reactions`, never write a row into `messages`.
 *
 * Best-effort: a missing parent (we never received it) is logged and
 * skipped so the webhook still acks 200 to Meta.
 */
async function handleReaction(
  message: WhatsAppMessage,
  conversationId: string,
  contactId: string
) {
  const reaction = message.reaction
  if (!reaction?.message_id) return

  const targetInternalId = await lookupInternalIdByMetaId(
    reaction.message_id,
    conversationId
  )
  if (!targetInternalId) {
    console.warn(
      '[webhook] reaction target message not found; skipping',
      reaction.message_id
    )
    return
  }

  // Empty emoji = removal (per Meta's Cloud API spec).
  if (!reaction.emoji) {
    const { error: delError } = await supabaseAdmin()
      .from('message_reactions')
      .delete()
      .eq('message_id', targetInternalId)
      .eq('actor_type', 'customer')
      .eq('actor_id', contactId)
    if (delError) {
      console.error('[webhook] reaction delete failed:', delError.message)
    }
    return
  }

  const { error: upsertError } = await supabaseAdmin()
    .from('message_reactions')
    .upsert(
      {
        message_id: targetInternalId,
        conversation_id: conversationId,
        actor_type: 'customer',
        actor_id: contactId,
        emoji: reaction.emoji,
      },
      { onConflict: 'message_id,actor_type,actor_id' }
    )
  if (upsertError) {
    console.error('[webhook] reaction upsert failed:', upsertError.message)
  }
}

async function processMessage(
  message: WhatsAppMessage,
  contact: WhatsAppWebhookContact | undefined,
  // Tenancy. Resolved from the matched whatsapp_config row; every
  // contact / conversation / message row created downstream is
  // stamped with this so any member of the account can see it.
  accountId: string,
  // Sender-of-record for inserts that need a NOT NULL user_id FK
  // (contacts, conversations). Always the admin who saved the
  // WhatsApp config; the choice is arbitrary post-017 but stable.
  configOwnerUserId: string,
  accessToken: string,
  // Per-account opt-out for the inbound-media mirror (migration 039).
  // See parseMessageContent for what it turns off.
  mirrorMedia: boolean,
  // Receiving business number. Used only for the observability log
  // below (never for tenancy/routing — that's already resolved into
  // accountId by the caller).
  phoneNumberId: string,
  wabaId: string | null,
  envelopeWabaId: string | undefined
) {
  // Server-side BSUID switch for THIS number (off unless account + phone_number_id + WABA are all listed). Off = the
  // behaviour before BSUID support existed: a BSUID is neither stored nor addressed.
  const bsuidEnabled = isBsuidPilotEnabledWithScopes({ accountId, wabaId, phoneNumberId, envelopeWabaId }, await getDbPilotScopes())

  // Resolve the sender's identity from the documented fields of BOTH the message and its contact entry: the phone
  // (`from`, else `wa_id`) when Meta shows it, otherwise the business-scoped user id (`from_user_id`, else
  // `contacts[].user_id`). Every one of them may be absent (see WhatsAppWebhookContact). This is still the point of no
  // return: nothing below may create a contact, conversation or message without a resolved identity, and the message
  // id is never used as one.
  const resolved = resolveInboundIdentity(message, contact)
  // Switch off: ignore every BSUID field so phone senders behave exactly as before and a BSUID-only sender is dropped as before.
  const identity: typeof resolved =
    bsuidEnabled || !resolved.ok
      ? resolved
      : {
          ...resolved,
          bsuid: undefined,
          parentBsuid: undefined,
          previousBsuid: undefined,
          username: undefined,
          warnings: resolved.warnings.filter((w) => w === 'sender_identity_mismatch'),
        }
  if (!identity.ok || (!bsuidEnabled && !identity.phone)) {
    // Presence flags only: never the ids, the phone or the message text.
    const present = identity.ok
      ? { from: Boolean(message.from), wa_id: Boolean(contact?.wa_id), from_user_id: Boolean(message.from_user_id), user_id: Boolean(contact?.user_id) }
      : identity.present
    console.warn('[webhook] inbound message dropped — sender identity unresolved', {
      reason: identity.ok ? 'missing_sender_identity' : identity.reason,
      message_type: message.type,
      // The WhatsApp message id embeds the sender's identifier, so an unresolved sender gets a short digest instead.
      message_ref: messageRef(message.id),
      phone_number_id: phoneNumberId,
      has_from: present.from,
      has_wa_id: present.wa_id,
      has_from_user_id: present.from_user_id,
      has_contact_user_id: present.user_id,
      bsuid_pilot: bsuidEnabled ? 'on' : 'off',
    })
    return
  }
  for (const warning of identity.warnings) {
    // Diagnostic only — never gates persistence. A disagreeing secondary field must not drop a message that has a
    // valid primary identity (see resolve-sender-identity.ts).
    console.warn(
      warning === 'sender_identity_mismatch'
        ? '[webhook] sender identity mismatch (using message.from; not dropped)'
        : '[webhook] sender identity warning (not dropped)',
      {
        reason: warning,
        message_type: message.type,
        ...(warning === 'sender_identity_mismatch' ? { message_id: message.id } : { message_ref: messageRef(message.id) }),
        phone_number_id: phoneNumberId,
      },
    )
  }

  // Find or create contact
  const contactOutcome = await resolveInboundContact(
    supabaseAdmin(),
    accountId,
    configOwnerUserId,
    identity,
    contact?.profile?.name?.trim() ?? ''
  )
  if (!contactOutcome) throw new Error('inbound_contact_resolution_failed')
  const contactRecord = contactOutcome.contact
  if (contactOutcome.conflict) {
    console.warn('[webhook] identity_conflict: phone and BSUID of one event belong to different contacts; nothing merged', {
      account_id: accountId,
      phone_contact_id: contactOutcome.conflict.phone_contact_id,
      bsuid_contact_id: contactOutcome.conflict.bsuid_contact_id,
    })
  }

  // A pure identity notice (the user changed number / BSUID) updated the link above; it is not customer content, so it
  // is neither stored nor offered to Flows.
  if (
    message.type === 'system' &&
    (message.system?.type === 'user_changed_user_id' || message.system?.type === 'user_changed_number')
  ) {
    return
  }

  // Blocked contact — hard operational stop. Nothing below this point
  // may run: no conversation open/reopen, no message insert, no
  // unread bump, no media mirror, no Flow/Automation/AI dispatch, no
  // outbound webhook event. Only a lightweight, content-free counter
  // is recorded (never the message text/media/id).
  if (contactRecord.blocked) {
    const { error: blockedRpcErr } = await supabaseAdmin().rpc('record_blocked_inbound', {
      p_contact_id: contactRecord.id,
      p_account_id: accountId,
      p_timestamp: new Date().toISOString(),
    })
    if (blockedRpcErr) {
      console.error('[webhook] record_blocked_inbound failed:', blockedRpcErr.message)
    }
    return
  }

  // Find or create conversation
  const convResult = await findOrCreateConversation(
    supabaseAdmin(),
    accountId,
    configOwnerUserId,
    contactRecord.id
  )
  if (!convResult) throw new Error('inbound_conversation_resolution_failed')
  const conversation = convResult.conversation

  // Emit conversation.created as soon as the thread is opened — BEFORE
  // the reaction short-circuit below — so a conversation first opened by
  // a reaction still fires the event, and a subscriber always sees the
  // thread open before its first message.received.
  if (convResult.created) {
    if (bsuidEnabled && !hasPhone(contactRecord)) {
      // Pilot hold: nothing about a phone-less contact goes to external endpoints (see webhooks/pilot-hold.ts).
      await auditExternalEventHeld(supabaseAdmin(), accountId, contactRecord.id, 'conversation.created')
    } else {
      await dispatchWebhookEvent(supabaseAdmin(), accountId, 'conversation.created', {
        conversation_id: conversation.id,
        contact_id: contactRecord.id,
      })
    }
  }

  // Reactions short-circuit here — they aren't messages. We never insert
  // into `messages`, never bump unread_count, never update last_message_text.
  // Done before parseMessageContent so the media-URL fetch is skipped.
  if (message.type === 'reaction') {
    await handleReaction(message, conversation.id, contactRecord.id)
    return
  }

  // A call permission answer is a notice for the agent, not a customer message: store it and stop. No unread bump,
  // reopen, Flow, automation, AI or external webhook. The permission itself was already saved by the caller.
  if (message.type === 'interactive' && message.interactive?.type === 'call_permission_reply') {
    const notice = buildCallPermissionNotice(message.interactive.call_permission_reply)
    const { error: noticeError } = await supabaseAdmin()
      .from('messages')
      .upsert(
        {
          conversation_id: conversation.id,
          sender_type: 'customer',
          content_type: 'interactive',
          content_text: notice.text,
          message_id: message.id,
          status: 'delivered',
          created_at: new Date(parseInt(message.timestamp) * 1000).toISOString(),
          interactive_reply_id: notice.marker,
        },
        { onConflict: 'conversation_id,message_id', ignoreDuplicates: true }
      )
    if (noticeError) {
      console.error('[webhook] call permission notice insert failed', { code: noticeError.code ?? 'unknown' })
      throw new Error('inbound_message_insert_failed')
    }
    return
  }

  // Parse message content based on type
  const { contentText, mediaUrl, mediaType, interactiveReplyId } =
    await parseMessageContent(
      message,
      accessToken,
      mirrorMedia ? { accountId } : null
    )

  // Resolve swipe-reply context if present. A missing parent is fine —
  // we just store NULL and the UI renders the message without a quote.
  let replyToInternalId: string | null = null
  if (message.context?.id) {
    replyToInternalId = await lookupInternalIdByMetaId(
      message.context.id,
      conversation.id
    )
    if (!replyToInternalId) {
      console.warn(
        '[webhook] reply context parent not found:',
        message.context.id
      )
    }
  }

  // Insert message — field names MUST match the messages table schema
  // (see supabase/migrations/001_initial_schema.sql):
  //   conversation_id, sender_type, content_type, content_text,
  //   media_url, media_type, template_name, message_id, status,
  //   created_at

  // The messages.content_type CHECK constraint (widened in migration 010
  // to add 'interactive' for button/list taps) allows:
  //   text, image, document, audio, video, location, template, interactive
  // Map incoming WhatsApp types that aren't in that list to the closest
  // allowed value so the INSERT doesn't fail with a constraint error.
  const ALLOWED_CONTENT_TYPES = new Set([
    'text', 'image', 'document', 'audio', 'video',
    'location', 'template', 'interactive',
  ])
  const contentType = ALLOWED_CONTENT_TYPES.has(message.type)
    ? message.type
    : message.type === 'sticker'
      ? 'image'         // stickers are images
      : message.type === 'button'
        ? 'interactive' // template quick-reply tap (issue #478)
        : 'text'        // reaction, unknown → text fallback

  // Determine whether this is the contact's very first inbound message
  // BEFORE we insert, so the count is accurate. Covers the case where
  // the contact row already exists (manual add / CSV import) but they've
  // never messaged us before — which new_contact_created wouldn't catch.
  const { count: priorCustomerMsgCount } = await supabaseAdmin()
    .from('messages')
    .select('id', { count: 'exact', head: true })
    .eq('conversation_id', conversation.id)
    .eq('sender_type', 'customer')
    // A permission notice must not use up the contact's first message.
    .or(NOT_CALL_PERMISSION_NOTICE)
  const isFirstInboundMessage = (priorCustomerMsgCount ?? 0) === 0

  // F3 write-ahead intent: recorded BEFORE the message exists, so a stored message always has its dispatch ledger row.
  const ledgerState = await ledgerBegin(supabaseAdmin(), accountId, message.id, isFirstInboundMessage, contactOutcome.wasCreated)

  // Idempotent insert. Meta retries webhook deliveries (a slow ack, a
  // transient 5xx), and each retry replays the exact same message.id. The
  // unique index on (conversation_id, message_id) added in migration 037
  // makes a replay conflict; `ignoreDuplicates` turns that into an ON
  // CONFLICT DO NOTHING, and the `.select()` then returns the inserted row
  // ONLY on a genuine first insert — an empty result means this delivery
  // was a replay. This is the single idempotency boundary that must sit
  // BEFORE the unread bump and all downstream fan-out below (issue #367).
  const { data: insertedRows, error: msgError } = await supabaseAdmin()
    .from('messages')
    .upsert(
      {
        conversation_id: conversation.id,
        sender_type: 'customer',
        content_type: contentType,
        content_text: contentText,
        media_url: mediaUrl,
        // Meta's MIME type for the attachment (migration 039). Was
        // discarded before, which forced the download path to guess an
        // extension from the fetched blob — impossible to do until the
        // bytes had already been fetched successfully.
        media_type: mediaType,
        message_id: message.id,
        status: 'delivered',
        created_at: new Date(parseInt(message.timestamp) * 1000).toISOString(),
        reply_to_message_id: replyToInternalId,
        // Only populated for content_type='interactive'. Migration 010 added
        // the column; null for every other content_type so existing inserts
        // behave identically.
        interactive_reply_id: interactiveReplyId,
      },
      { onConflict: 'conversation_id,message_id', ignoreDuplicates: true }
    )
    .select('id')

  if (msgError) {
    console.error('[webhook] inbound message insert failed', { code: msgError.code ?? 'unknown' })
    throw new Error('inbound_message_insert_failed')
  }

  // Replayed delivery: the message already exists, so acknowledge it as a
  // no-op. Returning here is what keeps a retry from double-bumping unread,
  // re-advancing flows, re-firing automations, re-invoking AI handling, and
  // re-dispatching public webhooks (issue #367).
  const isReplay = !insertedRows || insertedRows.length === 0
  if (isReplay) {
    console.info(
      '[webhook] duplicate inbound message ignored (idempotent replay):',
      hasPhone(contactRecord) ? message.id : messageRef(message.id)
    )
    // No ledger (unavailable) keeps the previous behaviour. A freshly created ledger row means the message PREDATES the ledger (legacy
    // message or an old redelivery): it was handled by the code of its time, so it is recorded as handled and never dispatched now.
    if (ledgerState !== 'existed') {
      if (ledgerState === 'created') await ledgerSkipLegacy(supabaseAdmin(), accountId, message.id)
      // 'unconfirmed' on a stored message: the row may have been written by this very call, so resuming it could dispatch an old message.
      // Same outcome as an unavailable ledger; the row stays 'pending' and visible to the ledger monitor.
      else if (ledgerState === 'unconfirmed') console.warn('[dispatch-ledger] replay not resumed: begin unconfirmed')
      return
    }
  }

  // Take ownership of the dispatch fan-out (fenced by a lease token). A replay resumes only what a crashed attempt did not finish.
  let ledger: LedgerRun | null = null
  let isFirstEffective = isFirstInboundMessage
  let contactCreatedEffective = contactOutcome.wasCreated
  if (ledgerState !== 'off') {
    const claim = await ledgerClaim(supabaseAdmin(), accountId, message.id)
    if (claim?.outcome === 'claimed' && claim.token) {
      ledger = ledgerRun(supabaseAdmin(), accountId, message.id, claim, contactRecord.id)
      // The flags of the FIRST attempt are authoritative: on a replay the message and the contact already exist.
      if (isReplay) { isFirstEffective = claim.isFirstInbound; contactCreatedEffective = claim.contactCreated }
    } else if (claim?.outcome === 'busy') {
      throw new Error('dispatch_in_progress') // another worker owns it; the durable inbox retries later
    } else if (!claim) {
      // The intent exists but we cannot take ownership of it (transient ledger failure). Dispatching now WITHOUT the ledger would leave
      // every step 'pending' and a later replay would dispatch the whole fan-out a second time. Returning on a resume would mark the
      // event processed and drop what the crashed attempt left undone. Fail instead: the message is already stored, and the retry
      // resumes through the ledger exactly once.
      throw new Error('dispatch_ledger_claim_unavailable')
    }
  }
  if (isReplay && !ledger) return // already completed, parked for reconciliation, or ledger unavailable: nothing to resume

  // Runs one dispatch step under the ledger (or plainly, exactly as before, when there is no ledger).
  const step = async <T,>(name: LedgerStep, fn: () => Promise<T>, opts?: { consumedOf?: (r: T) => boolean }): Promise<{ ran: boolean; value?: T }> =>
    ledger ? ledger.step(name, fn, opts) : { ran: true, value: await fn() }

  try {

  // Ad attribution ("Origen del cliente"). Additive and isolated: only on a genuine first insert, never throws, never changes how the message is processed.
  if (message.referral && !isReplay) {
    await captureAdAttribution(supabaseAdmin(), { accountId, contactId: contactRecord.id, referral: message.referral })
    // Additive click history for Meta conversions (best effort, never throws).
    await recordAdClick(supabaseAdmin(), { accountId, contactId: contactRecord.id, referral: message.referral })
    // Seller of the ad's campaign (best effort, never throws).
    await assignCampaignSeller(supabaseAdmin(), { accountId, conversationId: conversation.id, referral: message.referral })
  }

  // Update conversation. The unread bump is done DB-side (migration 037's
  // bump_conversation_on_inbound) rather than as a read-modify-write of the
  // snapshot loaded above: two inbound messages for the same conversation
  // can process concurrently, and computing `snapshot + 1` in the app let
  // both reads see the same value and write the same increment, losing one
  // (issue #369). The RPC increments in a single UPDATE and refreshes the
  // last-message summary in the same statement.
  // Bookkeeping that is NOT idempotent (unread counter, reopen, broadcast reply) runs only on the first insert, never on a resume.
  if (!isReplay) {
  const { error: convError } = await supabaseAdmin().rpc(
    'bump_conversation_on_inbound',
    {
      p_conversation_id: conversation.id,
      p_last_message_text: contentText || `[${message.type}]`,
    }
  )

  if (convError) {
    console.error('Error updating conversation:', convError)
  }

  // A customer writing again re-opens the thread (issue #409). Kept as a
  // separate conditional statement rather than a `status` field on the
  // update above so the write can be gated on the row's CURRENT status in
  // SQL — see the helper for why that matters.
  await reopenClosedConversation(supabaseAdmin(), conversation)

  // If this contact was a recent broadcast recipient, flag the reply
  // so the broadcast's `replied_count` advances (via the aggregate
  // trigger installed in migration 003).
  await flagBroadcastReplyIfAny(accountId, contactRecord.id)
  }

  // ============================================================
  // Flow runner dispatch.
  //
  // If the runner consumes the message (it either advanced an active
  // run or started a new one), we suppress the `new_message_received`
  // + `keyword_match` automation triggers for this inbound. Customer
  // is navigating the bot menu, not sending a fresh trigger word
  // that should fork into automations.
  //
  // The relationship-level triggers (`new_contact_created`,
  // `first_inbound_message`) still fire even when consumed — those
  // are about WHO is messaging, not what they said.
  //
  // Awaited (not fire-and-forget) because we need the `consumed`
  // result before deciding whether to dispatch automations. The
  // runner has its own try/catch and never throws. Accounts with
  // no active flows take the runner's early-exit "no_match" path
  // basically for free (one indexed SELECT for the active run).
  // ============================================================
  // The message offered to the Flow runner (identical for phone and phone-less contacts).
  const flowInboundMessage =
    interactiveReplyId
      ? {
          kind: 'interactive_reply' as const,
          reply_id: interactiveReplyId,
          reply_title: contentText ?? '',
          meta_message_id: message.id,
          ...(message.context?.id ? { context_message_id: message.context.id } : {}),
        }
      : {
          kind: 'text' as const,
          text: contentText ?? message.text?.body ?? '',
          meta_message_id: message.id,
        }

  // PILOT HOLD (phase 3): a contact known only by a WhatsApp user id is stored and visible in the Inbox. It is offered ONLY to the Flows
  // the database authorizes for it (bsuid_flow_scope: account switch on, flow enabled, not expired, this contact or the whole account).
  // Automations, tags-triggered sequences and the AI stay held, and so do external webhooks. With no authorized flow (the default) this is
  // exactly the previous hold. Every decision is audited. The send side re-checks the authorization on every message of the run.
  if (bsuidEnabled && !hasPhone(contactRecord)) {
    await step('flows', async () => {
    const allowedFlows = await bsuidFlowScope(accountId, contactRecord.id)
    let flowOutcome = 'not_offered'
    if (allowedFlows.length > 0) {
      const heldResult = await dispatchInboundToFlows({
        accountId,
        userId: configOwnerUserId,
        contactId: contactRecord.id,
        conversationId: conversation.id,
        message: flowInboundMessage,
        isFirstInboundMessage: isFirstEffective,
        restrictToFlowIds: allowedFlows,
      })
      flowOutcome = heldResult.consumed ? `flow_${heldResult.outcome ?? 'consumed'}` : 'no_flow_matched'
    }
    await supabaseAdmin()
      .rpc('audit_bsuid_event', { p_account_id: accountId, p_contact_id: contactRecord.id, p_event: 'automation_skipped', p_origin: 'inbound', p_detail: { reason: allowedFlows.length > 0 ? 'pilot_flows_only' : 'pilot_hold_phoneless_contact', message_type: message.type, flows: flowOutcome } })
      .then(undefined, () => undefined)
    // External endpoints get nothing for a phone-less contact during the pilot; the reception stays recorded internally.
    await auditExternalEventHeld(supabaseAdmin(), accountId, contactRecord.id, 'message.received')
    }) // end step 'flows' (phone-less contact)
    if (ledger) { await ledger.skip('automations'); await ledger.skip('ai'); await ledger.skip('webhook'); await ledger.finish() }
    return
  }

  const flowStep = await step('flows', () => dispatchInboundToFlows({
    accountId,
    userId: configOwnerUserId,
    contactId: contactRecord.id,
    conversationId: conversation.id,
    message: flowInboundMessage,
    isFirstInboundMessage: isFirstEffective,
    redelivery: isReplay,
    // Only used if the message has to wait its turn and no flow ends up using it: the same stages as below.
    downstream: { conversationId: conversation.id, configOwnerUserId, text: contentText ?? message.text?.body ?? '', interactiveReplyId: interactiveReplyId ?? null, automations: true, ai: { suppressWhenAutomationsActive: true } },
  }), { consumedOf: (r) => r.consumed })
  // On a resume where the Flow step already finished, its recorded verdict decides the content-level triggers below.
  // A Flow step left in reconciliation has an unknown verdict: assume it consumed the message, so content-level automations / the AI
  // never answer a message a Flow may already have answered.
  const flowConsumed = flowStep.ran ? flowStep.value?.consumed === true : (ledger?.flowConsumed ?? true)

  // Fire any automations that react to this webhook event. All dispatches
  // run here (not earlier) so the contact, conversation, and inbound
  // message all exist before any step — including send_message — runs.
  // Fire-and-forget: a slow or failing automation must not block the
  // webhook's 200 OK response to Meta.
  const inboundText = contentText ?? message.text?.body ?? ''
  const automationTriggers: (
    | 'new_contact_created'
    | 'first_inbound_message'
    | 'new_message_received'
    | 'keyword_match'
    | 'interactive_reply'
  )[] = []
  // Content-level triggers are suppressed when a flow consumed the
  // message — see the comment block above.
  if (!flowConsumed) {
    automationTriggers.push('new_message_received', 'keyword_match')
    // Interactive tap → fire the interactive_reply trigger too (only
    // meaningful when a button/list reply actually arrived). Enables
    // automation-only chained menus; when a Flow owns the menu it will
    // have consumed the reply and this is skipped.
    if (interactiveReplyId) {
      automationTriggers.push('interactive_reply')
    }
  }
  // new_contact_created fires only when the webhook just auto-created the
  // contact row. first_inbound_message fires whenever this is the contact's
  // first-ever customer-sent message — a superset that also catches
  // manually-imported contacts sending for the first time. We dispatch both
  // so users can pick whichever semantic they want; an automation that
  // listens to only one trigger runs only when that trigger matches.
  if (contactCreatedEffective) automationTriggers.unshift('new_contact_created')
  if (isFirstEffective) automationTriggers.unshift('first_inbound_message')
  // Awaited — not fire-and-forget. We're inside the route's `after()`
  // block, which only keeps the function alive for promises it can see, so
  // a detached dispatch can be frozen part-way through: the log row is
  // inserted, then the steps never run. That is issue #301's failure mode
  // recurring one level down, and it's what issue #409 reported as runs
  // logging zero steps. `runAutomationsForTrigger` owns its own try/catch
  // and never throws; the `.catch` is belt-and-braces so one trigger
  // type's failure can't skip the rest of the loop.
  await step('automations', async () => {
  for (const triggerType of automationTriggers) {
    await runAutomationsForTrigger({
      accountId,
      triggerType,
      contactId: contactRecord.id,
      context: {
        message_text: inboundText,
        conversation_id: conversation.id,
        // Only set on interactive taps; drives the interactive_reply
        // trigger's exact-id match.
        interactive_reply_id: interactiveReplyId ?? undefined,
      },
    }).catch((err) => console.error('[automations] dispatch failed:', err))
  }
  })

  // AI auto-reply. Runs only for plain-text inbound the deterministic
  // flow runner did NOT consume (flows win over the LLM), and only when
  // the account has enabled it. Awaited inside `after()` (same reason as
  // the webhook dispatch below); `dispatchInboundToAiReply` owns its
  // eligibility gates + try/catch and never throws.
  if (!flowConsumed && !interactiveReplyId && inboundText.trim()) {
    await step('ai', () => dispatchInboundToAiReply({
      accountId,
      conversationId: conversation.id,
      contactId: contactRecord.id,
      configOwnerUserId,
    }))
  } else if (ledger) {
    await ledger.skip('ai')
  }

  // message.received webhook (public API). Awaited — not fire-and-forget
  // — because we're inside the route's `after()` block, which only keeps
  // the function alive for promises it can see; a detached promise could
  // be frozen before it delivers. `dispatchWebhookEvent` early-exits
  // when the account has no matching endpoint and never throws.
  // (conversation.created is emitted earlier, right after the thread is
  // opened.)
  await step('webhook', () => dispatchWebhookEvent(supabaseAdmin(), accountId, 'message.received', {
    conversation_id: conversation.id,
    contact_id: contactRecord.id,
    whatsapp_message_id: message.id,
    content_type: contentType,
    text: contentText,
  }))
  if (ledger) await ledger.finish()
  } catch (err) {
    // Hand the row back so the next retry resumes at once instead of waiting for the lease; the error still reaches the durable inbox.
    if (ledger) await ledger.release(err instanceof Error ? err.message.slice(0, 60) : 'error')
    throw err
  }
}

async function parseMessageContent(
  message: WhatsAppMessage,
  accessToken: string,
  // Tenancy + opt-out for the media mirror. Null disables mirroring
  // entirely, which is what the account-level toggle does.
  mirror: { accountId: string } | null
): Promise<{
  contentText: string | null
  mediaUrl: string | null
  mediaType: string | null
  /**
   * For interactive button / list replies: the stable id of the tapped
   * option (whatever we put on the button when sending). Used by the
   * Flows engine to advance the per-contact run; persisted to
   * `messages.interactive_reply_id` so the inbox bubble can render the
   * tap with the right affordance. Null for everything else.
   */
  interactiveReplyId: string | null
}> {
  // getMediaUrl signature is (mediaId, accessToken) — earlier code had
  // the args swapped, so every verification hit an invalid Meta URL and
  // fell through to the catch block, leaving mediaUrl as null. That's
  // why images showed up as empty bubbles in the inbox.
  //
  // Beyond verifying, this is where inbound media gets COPIED into the
  // `chat-media` bucket (issue #466). Meta deletes media ~30 days after
  // receipt, so the `/api/whatsapp/media/<id>` proxy URL we used to
  // store is a pointer with an expiry date on it — every inbound
  // attachment silently became "Photo unavailable" a month later.
  // Mirroring stores a durable public URL instead.
  //
  // The mirror is strictly best-effort. `mirrorInboundMedia` swallows
  // its own failures and returns null, and we fall back to the proxy
  // URL — a webhook that throws would have Meta retry the delivery and
  // re-run everything downstream, which is a far worse outcome than an
  // attachment that expires.
  const verifyAndBuildUrl = async (
    mediaId: string,
    fileName?: string | null
  ): Promise<string | null> => {
    try {
      const info = await getMediaUrl({ mediaId, accessToken })

      if (mirror) {
        const mirrored = await mirrorInboundMedia({
          storage: supabaseAdmin().storage,
          accountId: mirror.accountId,
          mediaId,
          downloadUrl: info.url,
          accessToken,
          mimeType: info.mimeType,
          fileSize: info.fileSize,
          fileName,
          messageTimestamp: message.timestamp,
        })
        if (mirrored) return mirrored
      }

      return `/api/whatsapp/media/${mediaId}`
    } catch (error) {
      console.error(
        `Failed to verify media ${mediaId} with Meta:`,
        error instanceof Error ? error.message : error
      )
      return null
    }
  }

  // Default shape — each case overrides only the fields it cares about.
  // Keeps the new `interactiveReplyId` field DRY across every return site.
  const empty = {
    contentText: null,
    mediaUrl: null,
    mediaType: null,
    interactiveReplyId: null,
  }

  switch (message.type) {
    case 'text':
      return { ...empty, contentText: message.text?.body || null }

    case 'image':
      if (message.image?.id) {
        return {
          ...empty,
          contentText: message.image.caption || null,
          mediaUrl: await verifyAndBuildUrl(message.image.id),
          mediaType: message.image.mime_type,
        }
      }
      return empty

    case 'video':
      if (message.video?.id) {
        return {
          ...empty,
          contentText: message.video.caption || null,
          mediaUrl: await verifyAndBuildUrl(message.video.id),
          mediaType: message.video.mime_type,
        }
      }
      return empty

    case 'document':
      if (message.document?.id) {
        return {
          ...empty,
          contentText:
            message.document.caption || message.document.filename || null,
          // The sender's own filename becomes the mirrored object's
          // name, so saving the attachment yields `invoice.pdf` even
          // when a caption displaced the filename in content_text.
          mediaUrl: await verifyAndBuildUrl(
            message.document.id,
            message.document.filename
          ),
          mediaType: message.document.mime_type,
        }
      }
      return empty

    case 'audio':
      if (message.audio?.id) {
        return {
          ...empty,
          mediaUrl: await verifyAndBuildUrl(message.audio.id),
          mediaType: message.audio.mime_type,
        }
      }
      return empty

    case 'sticker':
      // Stickers are images under the hood. Treat them as such so the
      // MessageBubble renders the <img>. The caller maps the DB
      // content_type to 'image' for the CHECK constraint.
      if (message.sticker?.id) {
        return {
          ...empty,
          mediaUrl: await verifyAndBuildUrl(message.sticker.id),
          mediaType: message.sticker.mime_type,
        }
      }
      return empty

    case 'location':
      if (message.location) {
        const loc = message.location
        const locationText = [loc.name, loc.address, `${loc.latitude},${loc.longitude}`]
          .filter(Boolean)
          .join(' - ')
        return { ...empty, contentText: locationText }
      }
      return empty

    case 'reaction':
      return { ...empty, contentText: message.reaction?.emoji || null }

    case 'interactive': {
      // The customer tapped a reply button or a list row on a message
      // we previously sent. Meta delivers `interactive.button_reply` for
      // 3-button messages and `interactive.list_reply` for list messages.
      // Use the human-readable title as contentText so the inbox bubble
      // renders the tap legibly ("Existing customer"), and stash the
      // stable id separately so the Flows engine can route on it.
      const reply =
        message.interactive?.button_reply ?? message.interactive?.list_reply
      if (reply?.id) {
        return {
          ...empty,
          contentText: reply.title || reply.id,
          interactiveReplyId: reply.id,
        }
      }
      return { ...empty, contentText: '[Interactive reply]' }
    }

    case 'button': {
      // Quick-reply tap on a TEMPLATE message. Meta delivers these under
      // their own `button` envelope rather than `interactive` above, so
      // without this case they fell through to `default` and landed in
      // the inbox as "[Unsupported message type: button]" with a null
      // interactiveReplyId — which also meant the Flows engine and the
      // `interactive_reply` automation trigger never saw the tap, so
      // nothing chained off a broadcast reply (issue #478).
      //
      // `payload` is the stable value (the analogue of
      // `button_reply.id`); `text` is the visible label. Prefer the
      // payload for routing and the label for display, each falling
      // back to the other since a template may carry only one.
      const payload = message.button?.payload || null
      const label = message.button?.text || null
      return {
        ...empty,
        contentText: label || payload,
        interactiveReplyId: payload || label,
      }
    }

    default:
      return {
        ...empty,
        contentText: `[Unsupported message type: ${message.type}]`,
      }
  }
}
