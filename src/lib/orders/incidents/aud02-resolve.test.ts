import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { maybeResolveAud02Incident } from './aud02-resolve'

const context = { accountId: '11111111-1111-4111-8111-111111111111', userId: '22222222-2222-4222-8222-222222222222' }
const DOCUMENT = '33333333-3333-4333-8333-333333333333'
const ORDER = '44444444-4444-4444-8444-444444444444'
const INCIDENT = '55555555-5555-4555-8555-555555555555'

type Options = {
  enabled?: boolean
  incident?: { status: string; row_version: number } | null
  source?: { kind: string; association: string; order_id: string | null }
  rpc?: Array<{ data: unknown; error: unknown }>
}
function mock(options: Options = {}) {
  const answers: Record<string, unknown> = {
    logistics_incident_settings: { enabled: options.enabled ?? true },
    logistics_incidents: options.incident === null ? null : { id: INCIDENT, assignee_user_id: null, ...(options.incident ?? { status: 'detected', row_version: 1 }) },
    order_documents: options.source ?? { kind: 'voucher', association: 'manual', order_id: ORDER },
  }
  const queue = options.rpc ?? [
    { data: { ok: true, row_version: 2 }, error: null },
    { data: { ok: true, row_version: 3 }, error: null },
  ]
  const from = vi.fn((table: string) => {
    const chain = { select: () => chain, eq: () => chain, neq: () => chain, maybeSingle: async () => ({ data: answers[table], error: null }) }
    return chain
  })
  const rpc = vi.fn(async (_name: string, _args: Record<string, unknown>) => queue.shift()!)
  return { db: { from, rpc } as unknown as SupabaseClient, from, rpc }
}
const run = (m: ReturnType<typeof mock>) => maybeResolveAud02Incident(m.db, context, DOCUMENT, ORDER)

describe('AUD-02: resolution after a manual association', () => {
  it('does nothing while incidents are OFF', async () => {
    const m = mock({ enabled: false })
    expect(await run(m)).toBe('disabled')
    expect(m.from).toHaveBeenCalledTimes(1)
    expect(m.rpc).not.toHaveBeenCalled()
  })
  it('does nothing when there is no open incident for the voucher', async () => {
    const m = mock({ incident: null })
    expect(await run(m)).toBe('none')
    expect(m.rpc).not.toHaveBeenCalled()
  })
  it('takes a free incident and then resolves it, with the authenticated actor and versioned keys', async () => {
    const m = mock()
    expect(await run(m)).toBe('resolved')
    expect(m.rpc.mock.calls.map((c) => c[0])).toEqual(['assign_logistics_incident', 'resolve_logistics_incident'])
    expect(m.rpc.mock.calls[0][1]).toMatchObject({ p_account: context.accountId, p_actor: context.userId, p_assignee: context.userId, p_expected_version: 1, p_request_key: `aud02-take:${INCIDENT}:1` })
    expect(m.rpc.mock.calls[1][1]).toMatchObject({ p_expected_version: 2, p_request_key: `aud02-done:${INCIDENT}:2`, p_evidence: [{ kind: 'order_document', ref_id: DOCUMENT }] })
    for (const [, args] of m.rpc.mock.calls) expect((args.p_request_key as string).length).toBeLessThanOrEqual(100)
  })
  it('does not reassign an incident that is already in progress', async () => {
    const m = mock({ incident: { status: 'in_progress', row_version: 4 }, rpc: [{ data: { ok: true }, error: null }] })
    expect(await run(m)).toBe('resolved')
    expect(m.rpc.mock.calls.map((c) => c[0])).toEqual(['resolve_logistics_incident'])
  })
  it('leaves it open when the database says another person holds it', async () => {
    const m = mock({ incident: { status: 'in_progress', row_version: 4 }, rpc: [{ data: { ok: false, reason: 'supervisor_required' }, error: null }] })
    expect(await run(m)).toBe('left_open')
  })
  it('does not resolve what it could not take', async () => {
    const m = mock({ rpc: [{ data: { ok: false, reason: 'stale_version' }, error: null }] })
    expect(await run(m)).toBe('left_open')
    expect(m.rpc).toHaveBeenCalledTimes(1)
  })
  it('never closes when the voucher is not associated with that order', async () => {
    for (const source of [
      { kind: 'voucher', association: 'pending', order_id: null },
      { kind: 'voucher', association: 'manual', order_id: DOCUMENT },
      { kind: 'packaging_photo', association: 'direct', order_id: ORDER },
    ]) {
      const m = mock({ source })
      expect(await run(m)).toBe('stale')
      expect(m.rpc).not.toHaveBeenCalled()
    }
  })
  it('swallows RPC errors and exceptions', async () => {
    expect(await run(mock({ rpc: [{ data: null, error: { code: '42501' } }] }))).toBe('error')
    const m = mock()
    m.rpc.mockRejectedValueOnce(new Error('down'))
    expect(await run(m)).toBe('error')
  })
})
