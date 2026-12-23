import { beforeEach, describe, expect, it, vi } from 'vitest'

// CLOSE-FOLLOWUP-01, application side. Claim rules (transition, historical orders, pauses, window, concurrency) live in SQL:
// supabase/ci/admin-close-followup-test.sql.
const h = vi.hoisted(() => ({
  rpc: vi.fn(),
  start: vi.fn(),
  events: [] as unknown[],
  eventsError: null as null | { message: string },
  updates: [] as { values: Record<string, unknown>; filters: Record<string, unknown> }[],
}))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    rpc: h.rpc,
    from: (table: string) => {
      if (table === 'flow_run_events') return { select: () => ({ eq: async () => ({ data: h.events, error: h.eventsError }) }) }
      return {
        update: (values: Record<string, unknown>) => {
          const filters: Record<string, unknown> = {}
          const chain = {
            eq: (k: string, v: unknown) => { filters[k] = v; return chain },
            then: (ok: (v: unknown) => unknown) => { h.updates.push({ values, filters }); return ok({ error: null }) },
          }
          return chain
        },
      }
    },
  }),
}))
vi.mock('@/lib/flows/engine', () => ({ startFlowManually: h.start, FlowTurnUnavailableError: class extends Error {} }))

import { dispatchAdminCloseFollowups, verdictFromEvents } from './admin-close-followup'

const claim = { order_id: 'o1', account_id: 'a1', conversation_id: 'c1', closed_by: 'u1', flow_id: 'f1', claim_token: 't1', attempts: 1 }
const sent = { event_type: 'message_sent', payload: {} }
const intent = { event_type: 'node_entered', payload: { reason: 'send_intent' } }
const failed = (sent_state: string, meta_code?: number) => ({ event_type: 'error', payload: { diag: { sent_state, meta_code } } })
const started = { outcome: 'started', flow_run_id: 'run1', flow_id: 'f1', flow_name: 'Ofertas Herramientas' }

beforeEach(() => {
  h.rpc.mockReset().mockResolvedValue({ data: [claim], error: null })
  h.start.mockReset().mockResolvedValue(started)
  h.events = [intent, sent]
  h.eventsError = null
  h.updates = []
  vi.spyOn(console, 'error').mockImplementation(() => {})
})

describe('verdictFromEvents', () => {
  it('is sent only with a Meta message id, or when Meta accepted and only our bookkeeping failed', () => {
    expect(verdictFromEvents([intent, sent]).status).toBe('sent')
    expect(verdictFromEvents([sent, failed('not_sent')]).status).toBe('sent') // a later step failing never restarts the flow
    expect(verdictFromEvents([intent, failed('sent')]).status).toBe('sent')
  })
  it('retries only when nothing certainly went out', () => {
    expect(verdictFromEvents([intent, failed('not_sent')])).toEqual({ status: 'retry', reason: 'send_rejected' })
    expect(verdictFromEvents([])).toEqual({ status: 'retry', reason: 'flow_did_not_send' })
    expect(verdictFromEvents([intent, failed('not_sent', 131047)])).toEqual({ status: 'failed', reason: 'whatsapp_window_closed' })
  })
  it('never resends what may have reached the customer', () => {
    expect(verdictFromEvents([intent, failed('unknown')]).status).toBe('uncertain')
    expect(verdictFromEvents([intent]).status).toBe('uncertain')
  })
})

describe('dispatchAdminCloseFollowups', () => {
  it('starts the claimed flow as an automatic start and marks it sent under its claim token', async () => {
    expect(await dispatchAdminCloseFollowups({ orderId: 'o1' })).toBe(1)
    expect(h.rpc).toHaveBeenCalledWith('claim_admin_close_followups', { p_order: 'o1', p_manual: false, p_limit: 5 })
    expect(h.start).toHaveBeenCalledWith({ accountId: 'a1', initiatedByUserId: 'u1', flowId: 'f1', conversationId: 'c1', automatic: { triggerSource: 'order_admin_closed' } })
    expect(h.updates[0].values).toMatchObject({ status: 'sent', reason: null, flow_run_id: 'run1', claim_token: null })
    expect(h.updates[0].values.sent_at).toEqual(expect.any(String))
    expect(h.updates[0].filters).toEqual({ order_id: 'o1', claim_token: 't1' })
  })

  it('a Meta rejection stays pending for a later retry, without sent_at', async () => {
    h.events = [intent, failed('not_sent')]
    h.start.mockResolvedValue({ ...started, outcome: 'run_failed_immediately' })
    await dispatchAdminCloseFollowups()
    expect(h.updates[0].values).toMatchObject({ status: 'pending', reason: 'send_rejected', sent_at: null })
  })

  it('gives up after the last attempt, visibly and recoverably', async () => {
    h.rpc.mockResolvedValue({ data: [{ ...claim, attempts: 5 }], error: null })
    h.start.mockResolvedValue({ outcome: 'active_flow_exists' })
    await dispatchAdminCloseFollowups()
    expect(h.updates[0].values).toMatchObject({ status: 'failed', reason: 'active_flow_exists' })
  })

  it('records an unavailable flow as failed and an unconfirmed send as uncertain', async () => {
    h.start.mockResolvedValue({ outcome: 'flow_not_active' })
    await dispatchAdminCloseFollowups()
    h.start.mockRejectedValue(new Error('socket hang up'))
    await dispatchAdminCloseFollowups()
    h.start.mockResolvedValue(started)
    h.eventsError = { message: 'down' }
    await dispatchAdminCloseFollowups()
    expect(h.updates.map((u) => u.values.status)).toEqual(['failed', 'uncertain', 'uncertain'])
  })

  it('sends nothing when the database hands out nothing, or the migration is not applied; never throws', async () => {
    h.rpc.mockResolvedValue({ data: [], error: null })
    expect(await dispatchAdminCloseFollowups()).toBe(0)
    h.rpc.mockResolvedValue({ data: null, error: { code: 'PGRST202' } })
    expect(await dispatchAdminCloseFollowups()).toBe(0)
    h.rpc.mockRejectedValue(new Error('network'))
    expect(await dispatchAdminCloseFollowups()).toBe(0)
    expect(h.start).not.toHaveBeenCalled()
  })
})
