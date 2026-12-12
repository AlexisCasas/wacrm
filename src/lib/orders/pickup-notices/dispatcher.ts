// Fase 3 · F3-02B: sends ONE kind of thing, the pickup reminders the database has prepared, through the EXISTING WhatsApp send core
// (the order's own conversation, the same number, the same persisted messages, the same Meta status webhooks).
//
// BLOCKED BY DEFAULT. Without F3_PICKUP_NOTICES_SEND_ENABLED=true nothing is claimed; with it, the database still refuses every account
// without send_enabled, an approved decision and an APPROVED template. No schedule calls this.
//
// Same safety as the existing customer messages: claim (token + lease) -> build -> last check under the shipment lock -> send -> finish.
//   * rejected by Meta: `failed` and permanent, never retried;
//   * rate limited, or our own read failed before Meta: `failed` and transient, retried with backoff up to the attempt limit;
//   * Meta may have accepted (lost answer, message not saved): `uncertain`, never re-sent, a person resolves it.
import type { SupabaseClient } from '@supabase/supabase-js'

import { CONFIRMED_ITEM_COLUMNS, CONFIRMED_ORDER_COLUMNS, toOrder } from '@/lib/orders/confirmed-orders'
import { classifySendError } from '@/lib/orders/logistics/packaging'
import { buildTemplateBodyParams } from '@/lib/orders/logistics/template-params'
import { resolveTemplateRow } from '@/lib/whatsapp/template-body'
import { sendMessageToConversation, type SendMessageParams, type SendMessageResult } from '@/lib/whatsapp/send-message'

const ENABLED_VARIABLE = 'F3_PICKUP_NOTICES_SEND_ENABLED'
export const pickupNoticeSendServerEnabled = (env: Record<string, string | undefined> = process.env) => env[ENABLED_VARIABLE] === 'true'

export const NOTICE_MAX_ATTEMPTS = 3
export const NOTICE_BACKOFF_MINUTES = [5, 15, 60]
export const NOTICE_LEASE_SECONDS = 300

// Meta's throttling answers: the request was refused before anything was accepted, so trying again later cannot duplicate.
const RATE_LIMITED = /rate.?limit|too many (requests|messages)|\b(130429|131056|80007|133016)\b/i

export interface ClaimedNotice {
  id: string
  account_id: string
  order_id: string
  conversation_id: string | null
  template_name: string
  template_language: string
  template_params: unknown[]
  claim_token: string
  attempt: number
}

export type NoticeSendFn = (db: SupabaseClient, accountId: string, params: SendMessageParams) => Promise<SendMessageResult>
export interface DispatchDeps {
  env?: Record<string, string | undefined>
  now?: () => Date
  /** Injectable for tests; defaults to the real send core. */
  sendMessage?: NoticeSendFn
}

export interface DispatchSummary {
  claimed: number
  sent: number
  failed: number
  retried: number
  uncertain: number
  held: number
  errors: number
}
export const emptyDispatch = (): DispatchSummary => ({ claimed: 0, sent: 0, failed: 0, retried: 0, uncertain: 0, held: 0, errors: 0 })

export function classifyNoticeError(error: unknown): { outcome: 'failed' | 'uncertain'; code: string; retryable: boolean } {
  const verdict = classifySendError(error)
  if (verdict.outcome === 'failed' && verdict.code === 'meta_rejected' && error instanceof Error && RATE_LIMITED.test(error.message)) {
    return { outcome: 'failed', code: 'meta_rate_limited', retryable: true }
  }
  return { ...verdict, retryable: false }
}

type Outcome = 'sent' | 'failed' | 'retried' | 'uncertain' | 'held' | 'errors'

async function dispatchOne(admin: SupabaseClient, n: ClaimedNotice, deps: DispatchDeps): Promise<Outcome> {
  const now = () => (deps.now ? deps.now() : new Date())
  const finish = async (outcome: 'sent' | 'failed' | 'uncertain', extra: { code?: string; retryable?: boolean; wamid?: string; messageRow?: string; variables?: string[] } = {}): Promise<Outcome> => {
    const at = now()
    const backoff = NOTICE_BACKOFF_MINUTES[Math.min(n.attempt, NOTICE_BACKOFF_MINUTES.length) - 1] ?? NOTICE_BACKOFF_MINUTES[0]
    const { data, error } = await admin.rpc('finish_shalom_pickup_notice', {
      p_account: n.account_id,
      p_notice: n.id,
      p_token: n.claim_token,
      p_outcome: outcome,
      p_error_code: extra.code ?? null,
      p_retryable: extra.retryable === true,
      p_wamid: extra.wamid ?? null,
      p_message_row: extra.messageRow || null,
      p_variables: extra.variables ?? null,
      p_next_attempt_at: extra.retryable ? new Date(at.getTime() + backoff * 60_000).toISOString() : null,
      p_max_attempts: NOTICE_MAX_ATTEMPTS,
      p_now: at.toISOString(),
    })
    const result = data as { ok?: boolean; status?: string } | null
    // Not recorded: the row stays claimed or sending; the lease releases it or turns it `uncertain`. It is never re-sent from here.
    if (error || result?.ok !== true) return 'errors'
    if (result.status === 'pending') return 'retried'
    return outcome
  }

  if (!n.conversation_id) return finish('failed', { code: 'no_conversation' })
  const resolved = await resolveTemplateRow(admin, n.account_id, n.template_name, n.template_language)
  const template = resolved.row as { status?: string } | null
  if (resolved.malformed || !template) return finish('failed', { code: 'template_not_found' })
  if (resolved.language !== n.template_language || String(template.status ?? '').toUpperCase() !== 'APPROVED') {
    return finish('failed', { code: 'template_not_approved' })
  }

  const order = await admin.from('order_confirmations').select(`${CONFIRMED_ORDER_COLUMNS}, dni`).eq('account_id', n.account_id).eq('id', n.order_id).maybeSingle()
  const items = await admin.from('order_confirmation_items').select(CONFIRMED_ITEM_COLUMNS).eq('account_id', n.account_id).eq('order_id', n.order_id).order('line_number', { ascending: true })
  if (order.error || items.error || !order.data) return finish('failed', { code: 'lookup_failed', retryable: true })
  const shaped = toOrder(order.data as unknown as Parameters<typeof toOrder>[0], (items.data ?? []) as unknown as Parameters<typeof toOrder>[1])
  const built = buildTemplateBodyParams(
    { customer_name: shaped.customer_name, product_summary: shaped.product_summary, quantity: shaped.quantity, total: shaped.total, destination: shaped.destination, seller_name: shaped.seller_name, dni: null },
    n.template_params,
  )
  if (!built.ok) return finish('failed', { code: built.error })

  const marked = await admin.rpc('mark_shalom_pickup_notice_sending', { p_account: n.account_id, p_notice: n.id, p_token: n.claim_token, p_lease_seconds: NOTICE_LEASE_SECONDS, p_now: now().toISOString() })
  if (marked.error) return 'errors'
  // picked up, cancelled, guide changed, tracking doubtful, template or switch changed: the database recorded it and nothing is sent
  if ((marked.data as { ok?: boolean } | null)?.ok !== true) return 'held'

  let sent: SendMessageResult
  try {
    sent = await (deps.sendMessage ?? sendMessageToConversation)(admin, n.account_id, {
      conversationId: n.conversation_id,
      messageType: 'template',
      templateName: n.template_name,
      templateLanguage: n.template_language,
      templateParams: built.params,
      templateMessageParams: { body: built.params },
      origin: 'automated',
    })
  } catch (error) {
    const verdict = classifyNoticeError(error)
    return finish(verdict.outcome, { code: verdict.code, retryable: verdict.retryable, variables: built.params })
  }
  return finish('sent', { wamid: sent.whatsappMessageId, messageRow: sent.messageId, variables: built.params })
}

/** One pass for one account. Returns zeros without touching the database while the server variable is not 'true'. */
export async function dispatchPickupNotices(admin: SupabaseClient, accountId: string, deps: DispatchDeps = {}, limit = 20): Promise<DispatchSummary> {
  const summary = emptyDispatch()
  if (!pickupNoticeSendServerEnabled(deps.env)) return summary
  const { data, error } = await admin.rpc('claim_shalom_pickup_notices', {
    p_account: accountId,
    p_limit: limit,
    p_lease_seconds: NOTICE_LEASE_SECONDS,
    p_now: (deps.now ? deps.now() : new Date()).toISOString(),
  })
  if (error) {
    console.error('[pickup-notices] claim failed:', error.code)
    summary.errors += 1
    return summary
  }
  for (const notice of (data ?? []) as ClaimedNotice[]) {
    summary.claimed += 1
    const outcome = await dispatchOne(admin, notice, deps).catch((): Outcome => 'errors')
    summary[outcome] += 1
  }
  return summary
}
