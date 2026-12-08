import { describe, expect, it, vi } from 'vitest'
import type { AccountContext } from '@/lib/auth/account'
import { readNonPickupHistory } from './history-service'

vi.mock('@/lib/orders/logistics/access', () => ({
  resolveLogisticsAccess: vi.fn(async () => ({ kind: 'ok' })),
  denyUnlessLogisticsInDatabase: vi.fn(async () => null),
}))

const caseId = '11111111-2222-4333-8444-555555555555'
const opened = { case_id: caseId, version: 1, action: 'opened', from_status: null,
  to_status: 'in_review', actor_user_id: 'private-actor', actor_area: 'logistics', actor_name: 'Operador', assigned_name: null,
  reason: 'Seguimiento iniciado', created_at: '2026-12-05T12:00:00Z' }
const offered = { ...opened, version: 2, action: 'mark_offered', from_status: 'in_review',
  to_status: 'offered', reason: 'Oferta coordinada' }
function deps(rows: unknown[], found: boolean = true) {
  const limit = vi.fn(async () => ({ data: rows, error: null }))
  const order = vi.fn(() => ({ limit }))
  const lt = vi.fn(() => ({ order }))
  const eqEvent = vi.fn(() => ({ order, lt }))
  const eqEventAccount = vi.fn(() => ({ eq: eqEvent }))
  const eventSelect = vi.fn(() => ({ eq: eqEventAccount }))
  const maybeSingle = vi.fn(async () => ({ data: found ? { id: caseId } : null, error: null }))
  const eqCase = vi.fn(() => ({ maybeSingle }))
  const eqCaseAccount = vi.fn(() => ({ eq: eqCase }))
  const caseSelect = vi.fn(() => ({ eq: eqCaseAccount }))
  const from = vi.fn((name: string) => name === 'non_pickup_cases' ? { select: caseSelect } : { select: eventSelect })
  const ctx = { accountId: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee', supabase: { from } } as unknown as AccountContext
  return { ctx, from, lt, limit }
}
describe('F3-NR-03 authenticated history reader', () => {
  it('rejects browser account and unbounded limits before DB access', async () => {
    const d = deps([])
    expect(await readNonPickupHistory(d.ctx, caseId, new URLSearchParams('account_id=foreign'))).toMatchObject({ ok: false, status: 400 })
    expect(await readNonPickupHistory(d.ctx, caseId, new URLSearchParams('limit=51'))).toMatchObject({ ok: false, status: 400 })
    expect(d.from).not.toHaveBeenCalled()
  })
  it('does not reveal a missing or foreign case', async () => {
    const d = deps([], false)
    expect(await readNonPickupHistory(d.ctx, caseId, new URLSearchParams())).toMatchObject({ ok: false, status: 404 })
    expect(d.from).toHaveBeenCalledWith('non_pickup_cases')
  })
  it('returns a paginated redacted history in newest-first order', async () => {
    const d = deps([offered, opened])
    const result = await readNonPickupHistory(d.ctx, caseId, new URLSearchParams('limit=2'))
    expect(result).toMatchObject({ ok: true, body: { next_before_version: null } })
    if (!result.ok) return
    expect(result.body.events.map(x => x.version)).toEqual([2,1])
    expect(JSON.stringify(result.body)).not.toContain('private-actor')
    expect(d.limit).toHaveBeenCalledWith(3)
  })
  it('rejects malformed histories, instead of mixing other cases', async () => {
    const d = deps([{ ...opened, case_id: 'other' }])
    expect(await readNonPickupHistory(d.ctx, caseId, new URLSearchParams())).toMatchObject({ ok: false, status: 500 })
  })
  it('paginates a full event window without revealing operator identifiers', async () => {
    // Responses are sorted descending by PostgREST; the last row is lookahead.
    const history = Array.from({ length: 26 }, (_, i) => ({
      ...opened,
      version: 26 - i,
      action: (26 - i) === 1 ? 'opened' : 'refer',
      from_status: (26 - i) === 1 ? null : 'referred',
      to_status: (26 - i) === 1 ? 'in_review' : 'referred',
    }))
    const d = deps(history)
    const result = await readNonPickupHistory(d.ctx, caseId, new URLSearchParams('limit=25'))
    expect(result).toMatchObject({ ok: true, body: { next_before_version: 2 } })
    if (!result.ok) return
    expect(result.body.events).toHaveLength(25)
    expect(result.body.events.map(e => e.version)).toEqual(Array.from({ length: 25 }, (_, i) => 26 - i))
    expect(JSON.stringify(result.body)).not.toContain('private-actor')
    expect(d.limit).toHaveBeenCalledWith(26)
  })
  it('rejects repeated, negative and out-of-range cursors without querying events', async () => {
    const d = deps([])
    for (const query of ['before_version=-1', 'before_version=0',
      'before_version=1&before_version=2', 'limit=1&limit=2',
      'before_version=9007199254740992', 'limit=0']) {
      expect(await readNonPickupHistory(d.ctx, caseId, new URLSearchParams(query)))
        .toMatchObject({ ok: false, status: 400 })
    }
    expect(d.from).not.toHaveBeenCalled()
  })
  it('rejects event records whose case does not match the authenticated request', async () => {
    const d = deps([{ ...opened, case_id: 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee' }])
    expect(await readNonPickupHistory(d.ctx, caseId, new URLSearchParams()))
      .toMatchObject({ ok: false, status: 500 })
  })
  it('reads the prior page with a strict version cursor', async () => {
    const d = deps([opened])
    const result = await readNonPickupHistory(d.ctx, caseId, new URLSearchParams('before_version=2&limit=1'))
    expect(result.ok).toBe(true)
    expect(d.lt).toHaveBeenCalledWith('version', 2)
  })
})
