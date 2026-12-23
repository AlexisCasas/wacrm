// CLOSE-FOLLOWUP-01: sends the "Ofertas Herramientas" flow queued by an administrative closure (migration 20270222000000).
// The database decides whether a row may be sent (claim_admin_close_followups); this module sends it and records what Meta confirmed.
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { FlowTurnUnavailableError, startFlowManually, type StartFlowManuallyResult } from '@/lib/flows/engine'

const MAX_ATTEMPTS = 5
const RETRY_MINUTES = 5

export interface FollowupClaim {
  order_id: string
  account_id: string
  conversation_id: string
  closed_by: string
  flow_id: string
  claim_token: string
  attempts: number
}

/** `sent`: Meta accepted a message. `retry`: certainly nothing went out. `failed`: needs a person. `uncertain`: may have gone out, never resent. */
export type FollowupVerdict = { status: 'sent' | 'retry' | 'failed' | 'uncertain'; reason: string | null; flowRunId?: string }

type EventRow = { event_type: string; payload: { reason?: string; diag?: { sent_state?: string; meta_code?: number } } | null }

export function verdictFromEvents(events: EventRow[]): Omit<FollowupVerdict, 'flowRunId'> {
  if (events.some((e) => e.event_type === 'message_sent')) return { status: 'sent', reason: null }
  const diag = events.find((e) => e.event_type === 'error' && e.payload?.diag)?.payload?.diag
  if (diag?.sent_state === 'sent') return { status: 'sent', reason: null }
  // 131047: Meta's "outside the 24 hour window". Waiting a few minutes cannot fix it.
  if (diag?.meta_code === 131047) return { status: 'failed', reason: 'whatsapp_window_closed' }
  if (diag?.sent_state === 'not_sent') return { status: 'retry', reason: 'send_rejected' }
  if (diag || events.some((e) => e.payload?.reason === 'send_intent')) return { status: 'uncertain', reason: 'send_unconfirmed' }
  return { status: 'retry', reason: 'flow_did_not_send' }
}

async function send(claim: FollowupClaim): Promise<FollowupVerdict> {
  let result: StartFlowManuallyResult
  try {
    result = await startFlowManually({
      accountId: claim.account_id,
      initiatedByUserId: claim.closed_by,
      flowId: claim.flow_id,
      conversationId: claim.conversation_id,
      automatic: { triggerSource: 'order_admin_closed' },
    })
  } catch (err) {
    console.error('[admin-close-followup] start threw:', { order_id: claim.order_id, error: err instanceof Error ? err.message : String(err) })
    return err instanceof FlowTurnUnavailableError ? { status: 'retry', reason: 'contact_busy' } : { status: 'uncertain', reason: 'start_error' }
  }
  switch (result.outcome) {
    case 'started':
    case 'run_failed_immediately': {
      const { data, error } = await supabaseAdmin().from('flow_run_events').select('event_type, payload').eq('flow_run_id', result.flow_run_id)
      if (error) return { status: 'uncertain', reason: 'evidence_unreadable', flowRunId: result.flow_run_id }
      return { ...verdictFromEvents((data ?? []) as EventRow[]), flowRunId: result.flow_run_id }
    }
    case 'active_flow_exists':
    case 'contact_busy':
      return { status: 'retry', reason: result.outcome }
    case 'error':
      return { status: 'uncertain', reason: 'start_error' }
    default:
      return { status: 'failed', reason: result.outcome }
  }
}

async function record(claim: FollowupClaim, verdict: FollowupVerdict): Promise<void> {
  const exhausted = verdict.status === 'retry' && claim.attempts >= MAX_ATTEMPTS
  const status = verdict.status === 'retry' ? (exhausted ? 'failed' : 'pending') : verdict.status
  const now = new Date()
  const { error } = await supabaseAdmin()
    .from('order_admin_close_followups')
    .update({
      status,
      reason: verdict.reason,
      flow_run_id: verdict.flowRunId ?? null,
      claim_token: null,
      sent_at: status === 'sent' ? now.toISOString() : null,
      next_attempt_at: new Date(now.getTime() + RETRY_MINUTES * claim.attempts * 60_000).toISOString(),
      updated_at: now.toISOString(),
    })
    .eq('order_id', claim.order_id)
    .eq('claim_token', claim.claim_token)
  // Left in 'sending', the database turns it into 'uncertain' later: it can never be sent twice.
  if (error) console.error('[admin-close-followup] could not record the result:', { order_id: claim.order_id, status, error: error.message })
  if (status !== 'sent') console.error('[admin-close-followup] not sent:', { order_id: claim.order_id, status, reason: verdict.reason })
}

/** Never throws: an order stays closed whatever happens here, and whatever went wrong stays on its follow-up row. */
export async function dispatchAdminCloseFollowups(options: { orderId?: string; manual?: boolean; limit?: number } = {}): Promise<number> {
  try {
    const { data, error } = await supabaseAdmin().rpc('claim_admin_close_followups', {
      p_order: options.orderId ?? null,
      p_manual: options.manual === true,
      p_limit: options.limit ?? 5,
    })
    if (error) {
      // Function missing = migration not applied yet: the feature simply does not exist there.
      if (error.code !== 'PGRST202' && error.code !== '42883') console.error('[admin-close-followup] claim failed:', error.code)
      return 0
    }
    const claims = (Array.isArray(data) ? data : []) as FollowupClaim[]
    for (const claim of claims) await record(claim, await send(claim))
    return claims.length
  } catch (err) {
    console.error('[admin-close-followup] dispatch failed:', err instanceof Error ? err.message : err)
    return 0
  }
}

export interface FollowupState { status: string; reason: string | null }

/** `undefined`: the account does not use the follow-up (or it cannot be read). `null`: enabled, but this order has none. */
export async function readAdminCloseFollowup(accountId: string, orderId: string): Promise<FollowupState | null | undefined> {
  try {
    const db = supabaseAdmin()
    const settings = await db.from('order_admin_close_followup_settings').select('enabled').eq('account_id', accountId).maybeSingle()
    if (settings.error || settings.data?.enabled !== true) return undefined
    const row = await db.from('order_admin_close_followups').select('status, reason').eq('account_id', accountId).eq('order_id', orderId).maybeSingle()
    if (row.error) return undefined
    return (row.data as FollowupState | null) ?? null
  } catch {
    return undefined
  }
}
