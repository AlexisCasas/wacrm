import { describe, expect, it, vi } from 'vitest'

import { listCancellationRefunds, recordCancellationRefund } from './refunds'

const ACCOUNT = '11111111-1111-4111-8111-111111111111'
const ORDER = '22222222-2222-4222-8222-222222222222'
const PNG = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 0])
const input = { fileName: 'p.png', bytes: PNG, requestKey: 'refund-key-1', amount: '60,50', method: 'Yape', operationNumber: 'op-1', refundedOn: '2026-12-01', note: 'devuelto' }

const query = (data: unknown) => {
  const q = { select: () => q, eq: () => q, order: () => q, limit: () => q, maybeSingle: async () => ({ data, error: null }), then: (ok: (v: unknown) => unknown) => Promise.resolve({ data, error: null }).then(ok) }
  return q
}
const caller = (tables: Record<string, unknown>) => ({ accountId: ACCOUNT, userId: 'u', supabase: { from: (name: string) => query(tables[name] ?? null) } }) as never
const advanceRow = (over: Record<string, unknown> = {}) => ({
  order_id: ORDER, decision: 'yes', planned_amount: '0.30', paid_confirmed: '0.30', refunded: '0', unconfirmed: 0, version: 1, ...over,
})
const server = (enabled: boolean, rpcResult: unknown = null, rpcError: { code?: string } | null = null, advance: unknown[] = [advanceRow()]) => {
  const bucket = { upload: vi.fn(async () => ({ error: null })), remove: vi.fn(async () => ({})) }
  const rpc = vi.fn(async (name: string, args: Record<string, unknown>) => name === 'list_order_advances'
    ? { data: advance, error: null }
    : { data: rpcError ? null : rpcResult ?? { ok: true, refund_id: args.p_refund, replayed: false }, error: rpcError })
  const writes = () => rpc.mock.calls.filter(([name]) => name !== 'list_order_advances')
  return { bucket, rpc, writes, admin: { from: () => query({ recording_enabled: enabled }), storage: { from: () => bucket }, rpc } as never }
}
const cancelled = { order_advance_decisions: [] }

describe('recorded refunds', () => {
  it('stores nothing while the account has the feature off', async () => {
    const s = server(false)
    expect(await recordCancellationRefund(caller(cancelled), s.admin, ORDER, input)).toMatchObject({ ok: false, error: 'feature_disabled' })
    expect(s.bucket.upload).not.toHaveBeenCalled()
  })

  it('refuses a file that is not an image or PDF, and an order without a cancellation or follow-up case', async () => {
    const s = server(true)
    expect(await recordCancellationRefund(caller(cancelled), s.admin, ORDER, { ...input, bytes: new TextEncoder().encode('<svg/>') })).toMatchObject({ error: 'unsupported_file_type' })
    const none = server(true, null, null, [])
    expect(await recordCancellationRefund(caller({}), none.admin, ORDER, input)).toMatchObject({ error: 'not_found' })
    expect(s.bucket.upload).not.toHaveBeenCalled()
    expect(none.bucket.upload).not.toHaveBeenCalled()
  })

  it('records with a private path and a normalised amount', async () => {
    const s = server(true)
    expect(await recordCancellationRefund(caller(cancelled), s.admin, ORDER, input)).toMatchObject({ ok: true })
    expect(s.writes()[0][1]).toMatchObject({ p_amount: '60.50', p_account: ACCOUNT })
    expect(String(s.writes()[0][1].p_storage_path)).toMatch(new RegExp(`^account-${ACCOUNT}/orders/${ORDER}/refund-proofs/`))
    expect(s.bucket.remove).not.toHaveBeenCalled()
  })

  it('removes the upload when the database refuses, and keeps it when the outcome is unknown', async () => {
    const refused = server(true, { ok: false, reason: 'exceeds_paid' })
    expect(await recordCancellationRefund(caller(cancelled), refused.admin, ORDER, input)).toMatchObject({ status: 409, error: 'exceeds_paid' })
    expect(refused.bucket.remove).toHaveBeenCalled()
    const unknown = server(true, null, {})
    expect(await recordCancellationRefund(caller(cancelled), unknown.admin, ORDER, input)).toMatchObject({ status: 500 })
    expect(unknown.bucket.remove).not.toHaveBeenCalled()
  })

  it('summarises in cents and ignores voided records', async () => {
    const rows = [{ id: 'a', amount: '0.10' }, { id: 'b', amount: '0.20' }, { id: 'c', amount: '5.00' }]
    const tables = caller({
      order_cancellation_refunds: rows,
      order_cancellation_refund_voids: [{ refund_id: 'c', reason: 'x', actor_name: 'S', created_at: '' }],
    })
    expect(await listCancellationRefunds(tables, server(true).admin, ORDER, 'logistics'))
      .toMatchObject({ ok: true, body: { can_record: true, can_void: false, blocked: null, planned: 0.3, recorded: 0.3, remaining: 0 } })
    expect(await listCancellationRefunds(tables, server(true).admin, ORDER, 'supervisor')).toMatchObject({ body: { can_void: true } })
  })

  it('offers no recording without a yes decision or with unreconciled payments', async () => {
    const empty = caller({ order_cancellation_refunds: [], order_cancellation_refund_voids: [] })
    const pending = server(true, null, null, [advanceRow({ decision: 'pending', planned_amount: null })])
    expect(await listCancellationRefunds(empty, pending.admin, ORDER, 'collections')).toMatchObject({ body: { can_record: false, blocked: 'decision_required', planned: 0 } })
    const ambiguous = server(true, null, null, [advanceRow({ unconfirmed: 1 })])
    expect(await listCancellationRefunds(empty, ambiguous.admin, ORDER, 'collections')).toMatchObject({ body: { can_record: false, blocked: 'unreconciled_payments' } })
  })
})
