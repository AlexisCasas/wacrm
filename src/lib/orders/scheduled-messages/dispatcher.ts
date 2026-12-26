// Sends the due scheduled messages through the same send core as the Inbox. The database decides what is due and hands each
// row to one worker (claim_order_scheduled_messages); this module checks the 24 h window, sends and records the outcome.
// Payment, confirmation or a reply of the customer are deliberately not looked at: cancelling is a person's decision.
import type { SupabaseClient } from '@supabase/supabase-js'

import { supabaseAdmin } from '@/lib/flows/admin-client'
import { manualReceiptWindowIsOpen } from '@/lib/orders/manual-carrier-window'
import { sendMessageToConversation, type SendMessageParams, type SendMessageResult } from '@/lib/whatsapp/send-message'
import { classifyScheduledSendError } from './classify'
import { readLastInbound } from './window'

export const SCHEDULED_AUDIO_BUCKET = 'scheduled-audio'
const HISTORY_BUCKET = 'chat-media'
export const MAX_ATTEMPTS = 3
const BACKOFF_MINUTES = [2, 5]
const LATE_MARGIN_MS = 15 * 60_000
const PASS_LIMIT = 10
const PASS_BUDGET_MS = 40_000

export interface ScheduledClaim {
  id: string
  account_id: string
  contact_id: string
  conversation_id: string
  kind: 'text' | 'audio'
  body: string | null
  audio_path: string | null
  audio_mime: string | null
  audio_voice: boolean
  send_at: string
  created_by: string
  claim_token: string
  attempts: number
}

export interface DispatchDeps {
  now?: () => Date
  send?: (db: SupabaseClient, accountId: string, params: SendMessageParams) => Promise<SendMessageResult>
}

type Patch = Record<string, unknown>

/** Writes only while this worker still owns the row. */
async function settle(db: SupabaseClient, claim: ScheduledClaim, patch: Patch): Promise<boolean> {
  const { data, error } = await db
    .from('order_scheduled_messages')
    .update(patch)
    .eq('id', claim.id)
    .eq('claim_token', claim.claim_token)
    .eq('status', 'sending')
    .select('id')
  if (error) console.error('[scheduled-messages] could not record:', { id: claim.id, code: error.code })
  return !error && (data?.length ?? 0) > 0
}

function finished(status: 'sent' | 'not_sent' | 'uncertain', reason: string | null, now: Date, extra: Patch = {}): Patch {
  return { status, reason, claim_token: null, finished_at: now.toISOString(), updated_at: now.toISOString(), ...extra }
}

async function giveUpOrRetry(db: SupabaseClient, claim: ScheduledClaim, reason: string, detail: string | null, now: Date): Promise<string> {
  const delay = BACKOFF_MINUTES[Math.min(claim.attempts, BACKOFF_MINUTES.length) - 1] ?? BACKOFF_MINUTES[0]
  const next = now.getTime() + delay * 60_000
  if (claim.attempts >= MAX_ATTEMPTS || next > Date.parse(claim.send_at) + LATE_MARGIN_MS) {
    await settle(db, claim, finished('not_sent', reason, now, { failure_detail: detail }))
    return 'not_sent'
  }
  await settle(db, claim, {
    status: 'scheduled', reason, failure_detail: detail, claim_token: null, send_started_at: null,
    next_attempt_at: new Date(next).toISOString(), updated_at: now.toISOString(),
  })
  return 'retried'
}

/** Unreadable (or the migration is missing) counts as not spent: the retry is then refused by the send check anyway. */
async function grantSpent(db: SupabaseClient, claim: ScheduledClaim): Promise<boolean> {
  const { data, error } = await db.from('bsuid_scheduled_authorizations').select('id').eq('message_id', claim.id).eq('consumed_claim_token', claim.claim_token).limit(1)
  return !error && (data?.length ?? 0) > 0
}

/** Copies the private audio to where the chat history keeps its media, as the Inbox composer does. */
async function copyToHistory(db: SupabaseClient, claim: ScheduledClaim): Promise<{ path: string; url: string }> {
  const source = await db.storage.from(SCHEDULED_AUDIO_BUCKET).download(claim.audio_path!)
  if (source.error || !source.data) throw new Error('audio_unreadable')
  const extension = claim.audio_path!.split('.').pop()
  const path = `account-${claim.account_id}/scheduled-${claim.id}.${extension}`
  const stored = await db.storage.from(HISTORY_BUCKET).upload(path, new Uint8Array(await source.data.arrayBuffer()), {
    contentType: claim.audio_mime ?? 'audio/ogg', upsert: true,
  })
  if (stored.error) throw new Error('audio_copy_failed')
  return { path, url: db.storage.from(HISTORY_BUCKET).getPublicUrl(path).data.publicUrl }
}

async function dropCopy(db: SupabaseClient, path: string | null): Promise<void> {
  if (!path) return
  const { error } = await db.storage.from(HISTORY_BUCKET).remove([path])
  if (error) console.error('[scheduled-messages] could not remove an unused audio copy:', error.message)
}

export async function dispatchOne(db: SupabaseClient, claim: ScheduledClaim, deps: DispatchDeps = {}): Promise<string> {
  const now = () => deps.now?.() ?? new Date()
  let copy: { path: string; url: string } | null = null
  try {
    // Checked here, right before sending. Closed: nothing is sent, no template replaces it and nothing is retried.
    const lastInbound = await readLastInbound(db, claim.account_id, claim.contact_id)
    if (!manualReceiptWindowIsOpen(lastInbound, now().getTime())) {
      await settle(db, claim, finished('not_sent', 'window_closed', now()))
      return 'not_sent'
    }
    if (claim.kind === 'audio') copy = await copyToHistory(db, claim)
  } catch (error) {
    console.error('[scheduled-messages] preparation failed:', { id: claim.id, error: error instanceof Error ? error.message : String(error) })
    return giveUpOrRetry(db, claim, 'preparation_failed', null, now())
  }

  // The point of no return: from here a worker that dies leaves the message 'uncertain', never to be sent again.
  const started = await settle(db, claim, { send_started_at: now().toISOString(), history_path: copy?.path ?? null })
  if (!started) return 'skipped'

  let sent: SendMessageResult
  try {
    sent = await (deps.send ?? sendMessageToConversation)(db, claim.account_id, {
      conversationId: claim.conversation_id,
      messageType: claim.kind,
      contentText: claim.kind === 'text' ? claim.body : null,
      mediaUrl: copy?.url ?? null,
      voiceNote: claim.kind === 'audio' && claim.audio_voice,
      // For a phone this sends exactly as before. A hidden number needs the authorization of this very row and claim.
      origin: 'scheduled_message',
      scheduledMessage: {
        messageId: claim.id, claimToken: claim.claim_token, conversationId: claim.conversation_id, kind: claim.kind,
        body: claim.kind === 'text' ? claim.body : null,
      },
      senderId: claim.created_by,
      // A reminder prepared earlier is not somebody attending the chat: unread state and running flows stay as they are.
      preserveConversationState: true,
    })
  } catch (error) {
    const verdict = classifyScheduledSendError(error)
    console.error('[scheduled-messages] send failed:', { id: claim.id, outcome: verdict.outcome, reason: verdict.reason })
    // A copy that no message uses is removed; after an unknown outcome it stays, WhatsApp may still fetch it.
    if (verdict.outcome !== 'uncertain') await dropCopy(db, copy?.path ?? null)
    // A hidden-number grant covers ONE call to Meta: once spent, even a clear "try later" is not retried.
    if (verdict.outcome === 'retry') {
      if (!(await grantSpent(db, claim))) return giveUpOrRetry(db, claim, verdict.reason, verdict.detail, now())
      await settle(db, claim, finished('not_sent', verdict.reason, now(), { failure_detail: verdict.detail }))
      return 'not_sent'
    }
    await settle(db, claim, finished(verdict.outcome, verdict.reason, now(), { failure_detail: verdict.detail }))
    return verdict.outcome
  }
  // If this write is lost the row stays 'sending' and becomes 'uncertain': it can never be sent twice.
  await settle(db, claim, finished('sent', null, now(), { message_id: sent.messageId }))
  return 'sent'
}

/** Removes queued audio files. A history copy is only removed when no message uses it. */
export async function purgeScheduledAudio(db: SupabaseClient, limit = 20): Promise<number> {
  const { data, error } = await db
    .from('order_scheduled_message_purges')
    .select('id, account_id, bucket, path, attempts')
    .lte('purge_after', new Date().toISOString())
    .order('purge_after', { ascending: true })
    .limit(limit)
  if (error) {
    if (error.code !== '42P01' && error.code !== 'PGRST205') console.error('[scheduled-messages] purge queue unreadable:', error.code)
    return 0
  }
  let removed = 0
  for (const item of (data ?? []) as { id: number; account_id: string; bucket: string; path: string; attempts: number }[]) {
    const later = () => db.from('order_scheduled_message_purges')
      .update({ attempts: item.attempts + 1, purge_after: new Date(Date.now() + 3600_000).toISOString() }).eq('id', item.id)
    // Fail closed: only the two buckets this feature writes, and only inside the owner's folder.
    if ((item.bucket !== SCHEDULED_AUDIO_BUCKET && item.bucket !== HISTORY_BUCKET) || !item.path.startsWith(`account-${item.account_id}/`)) {
      await later()
      continue
    }
    if (item.bucket === HISTORY_BUCKET) {
      const url = db.storage.from(HISTORY_BUCKET).getPublicUrl(item.path).data.publicUrl
      const used = await db.from('messages').select('id').eq('media_url', url).limit(1)
      if (used.error) { await later(); continue }
      if (used.data?.length) {
        await db.from('order_scheduled_message_purges').delete().eq('id', item.id)
        continue
      }
    }
    const result = await db.storage.from(item.bucket).remove([item.path])
    if (result.error) { await later(); continue }
    if (item.bucket === SCHEDULED_AUDIO_BUCKET) {
      await db.from('order_scheduled_messages').update({ audio_purged_at: new Date().toISOString() }).eq('audio_path', item.path)
    }
    await db.from('order_scheduled_message_purges').delete().eq('id', item.id)
    removed++
  }
  return removed
}

/** One cron pass. Never throws. Claims one message at a time so nothing waits reserved behind a slow send. */
export async function dispatchScheduledMessages(deps: DispatchDeps & { db?: SupabaseClient } = {}): Promise<number> {
  let processed = 0
  try {
    const db = deps.db ?? supabaseAdmin()
    const startedAt = Date.now()
    while (processed < PASS_LIMIT && Date.now() - startedAt < PASS_BUDGET_MS) {
      const { data, error } = await db.rpc('claim_order_scheduled_messages', { p_limit: 1 })
      if (error) {
        // Function missing = migration not applied: the feature does not exist there.
        if (error.code !== 'PGRST202' && error.code !== '42883') console.error('[scheduled-messages] claim failed:', error.code)
        return processed
      }
      const [claim] = (Array.isArray(data) ? data : []) as ScheduledClaim[]
      if (!claim) break
      await dispatchOne(db, claim, deps)
      processed++
    }
    await purgeScheduledAudio(db)
  } catch (error) {
    console.error('[scheduled-messages] pass failed:', error instanceof Error ? error.message : error)
  }
  return processed
}
