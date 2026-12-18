import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

// REAL inbound processor and REAL dispatch ledger client; the database is in memory and the engines are stubs that count dispatches.
// What is under test: a gateway 503 on the ledger neither loses a dispatch nor repeats one. Synthetic data only.

const h = vi.hoisted(() => ({ db: null as unknown, flows: vi.fn(), automations: vi.fn(), ai: vi.fn(), webhook: vi.fn() }))

vi.mock('@supabase/supabase-js', () => ({
  createClient: () => ({
    from: (...a: unknown[]) => (h.db as { from: (...x: unknown[]) => unknown }).from(...a),
    rpc: (...a: unknown[]) => (h.db as { rpc: (...x: unknown[]) => unknown }).rpc(...a),
  }),
}))
vi.mock('@/lib/whatsapp/encryption', () => ({ decrypt: (v: string) => v }))
vi.mock('@/lib/whatsapp/bsuid-flow-auth', () => ({ getDbPilotScopes: async () => [], bsuidFlowScope: async () => [] }))
vi.mock('@/lib/contacts/resolve-identity', () => ({
  resolveInboundContact: async () => ({ contact: { id: 'ct', phone: '51900000001', blocked: false }, wasCreated: false }),
}))
vi.mock('@/lib/conversations/find-or-create', () => ({
  findOrCreateConversation: async () => ({ conversation: { id: 'cv', status: 'open' }, created: false }),
}))
vi.mock('@/lib/flows/engine', () => ({ dispatchInboundToFlows: h.flows }))
vi.mock('@/lib/automations/engine', () => ({ runAutomationsForTrigger: h.automations }))
vi.mock('@/lib/ai/auto-reply', () => ({ dispatchInboundToAiReply: h.ai }))
vi.mock('@/lib/webhooks/deliver', () => ({ dispatchWebhookEvent: h.webhook }))

import { createMemoryDb } from '@/lib/flows/test-support/memory-db'
import { processWebhook } from './webhook-processor'

const WAMID = 'wamid.synthetic-503'
const payload = {
  entry: [{ id: 'qa-waba', changes: [{ field: 'messages', value: {
    messaging_product: 'whatsapp',
    metadata: { display_phone_number: '+51 000000000', phone_number_id: 'pn-qa' },
    contacts: [{ wa_id: '51900000001', profile: { name: 'QA' } }],
    messages: [{ id: WAMID, from: '51900000001', timestamp: '1760000000', type: 'text', text: { body: 'hola' } }],
  } }] }],
}

interface Options {
  stored?: boolean
  ledgerRow?: boolean
  /** Calls that RUN in the database and then answer 503 (the response was lost). */
  lost?: Record<string, number>
  /** Calls answered 503 without running. */
  refused?: Record<string, number>
}

function setup(o: Options = {}) {
  const mem = createMemoryDb({
    whatsapp_config: [{ account_id: 'acct', user_id: 'u', phone_number_id: 'pn-qa', access_token: 't' }],
    messages: o.stored ? [{ id: 'm-1', conversation_id: 'cv', message_id: WAMID, sender_type: 'customer' }] : [],
  })
  let row: { completed: boolean } | null = o.ledgerRow ? { completed: false } : null
  const lost = { ...o.lost }
  const refused = { ...o.refused }
  const calls: string[] = []
  const answer = (fn: string): unknown => {
    if (fn === 'inbound_dispatch_begin') { if (row) return false; row = { completed: false }; return true }
    if (fn === 'inbound_dispatch_claim') {
      return [{ outcome: 'claimed', token: 'tok', is_first_inbound: true, contact_created: false, flow_consumed: null, attempts: 1,
        steps: { flows: 'pending', automations: 'pending', ai: 'pending', webhook: 'pending' } }]
    }
    if (fn === 'inbound_dispatch_finish') { row!.completed = true; return 'completed' }
    return true
  }
  h.db = {
    // The memory db has no `.or()`; the processor only uses it to skip call permission notices, and there are none here.
    from: (name: string) => {
      const q = mem.client.from(name)
      return Object.assign(q, { or: () => q })
    },
    rpc: (fn: string) => {
      calls.push(fn)
      const gateway = { data: null, error: { message: 'upstream connect error' }, status: 503 }
      if ((refused[fn] ?? 0) > 0) { refused[fn] -= 1; return Promise.resolve(gateway) }
      const data = fn.startsWith('inbound_dispatch_') ? answer(fn) : null
      if ((lost[fn] ?? 0) > 0) { lost[fn] -= 1; return Promise.resolve(gateway) }
      return Promise.resolve({ data, error: null, status: 200 })
    },
  }
  return { mem, calls, row: () => row }
}

beforeEach(() => {
  h.flows.mockResolvedValue({ consumed: false })
  h.automations.mockResolvedValue(undefined) // the processor chains `.catch` on this one
  for (const level of ['info', 'warn', 'error'] as const) vi.spyOn(console, level).mockImplementation(() => {})
})
afterEach(() => vi.restoreAllMocks())

describe('inbound processing and sporadic 503 on the dispatch ledger', () => {
  it('new message, begin answer lost: dispatches once, under the ledger', async () => {
    const { calls, row } = setup({ lost: { inbound_dispatch_begin: 1 } })
    await processWebhook(payload)
    expect(h.flows).toHaveBeenCalledTimes(1)
    expect(h.ai).toHaveBeenCalledTimes(1)
    expect(h.webhook).toHaveBeenCalledTimes(1)
    expect(calls.filter((c) => c === 'inbound_dispatch_begin')).toHaveLength(2)
    expect(row()).toEqual({ completed: true })
  })

  it('stored message with no earlier row, begin answer lost: never dispatched', async () => {
    const { calls } = setup({ stored: true, lost: { inbound_dispatch_begin: 1 } })
    await processWebhook(payload)
    expect(h.flows).not.toHaveBeenCalled()
    expect(h.automations).not.toHaveBeenCalled()
    expect(h.webhook).not.toHaveBeenCalled()
    expect(calls).not.toContain('inbound_dispatch_claim')
    expect(calls).not.toContain('inbound_dispatch_skip_legacy')
  })

  it('stored message with no earlier row, begin refused once: recorded as legacy', async () => {
    const { calls } = setup({ stored: true, refused: { inbound_dispatch_begin: 1 } })
    await processWebhook(payload)
    expect(h.flows).not.toHaveBeenCalled()
    expect(calls).toContain('inbound_dispatch_skip_legacy')
  })

  it('resume with the claim refused once: resumes and dispatches once', async () => {
    const { row } = setup({ stored: true, ledgerRow: true, refused: { inbound_dispatch_claim: 1 } })
    await processWebhook(payload)
    expect(h.flows).toHaveBeenCalledTimes(1)
    expect(row()).toEqual({ completed: true })
  })

  it('resume with the claim unavailable: fails so the durable inbox retries, dispatching nothing', async () => {
    setup({ stored: true, ledgerRow: true, refused: { inbound_dispatch_claim: 99 } })
    await expect(processWebhook(payload)).rejects.toThrow('dispatch_ledger_claim_unavailable')
    expect(h.flows).not.toHaveBeenCalled()
  })
})
