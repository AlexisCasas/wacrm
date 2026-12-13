import { describe, expect, it, vi } from 'vitest'
import { earlyNotFoundAttention, provesNotFoundStreak } from './not-found-attention'
import type { ClaimedShipment } from './poller'

const now = new Date('2026-12-13T15:00:00Z')
const ago = (hours: number) => new Date(now.getTime() - hours * 3_600_000).toISOString()
const history = Array.from({ length: 7 }, (_, i) => ({ outcome: 'not_found', finished_at: ago(2 + i * 2) }))
const row: ClaimedShipment = { order_id: 'order', account_id: 'account', tracking_number: '12345678', tracking_code: 'QA12',
  identifier_version: 2, claim_token: 'claim', first_failure_at: ago(14), consecutive_failures: 7, logistic_status: 'at_origin' }

function db(data: unknown, error: unknown = null) {
  const q = { select: vi.fn(), eq: vi.fn(), gte: vi.fn(), lt: vi.fn(), order: vi.fn(), limit: vi.fn(async () => ({ data, error })) }
  for (const name of ['select','eq','gte','lt','order'] as const) q[name].mockReturnValue(q)
  const from = vi.fn(() => q)
  return { admin: { from } as never, from, q }
}

describe('SHALOM-LOAD-03A strict not_found evidence', () => {
  it('accepts eight including the current answer only when the streak spans twelve hours', () => {
    expect(provesNotFoundStreak(history, now)).toBe(true)
    expect(provesNotFoundStreak(history.slice(0, 6), now)).toBe(false)
    expect(provesNotFoundStreak(history.map((r, i) => ({ ...r, finished_at: ago(i + 1) })), now)).toBe(false)
    expect(provesNotFoundStreak(history.map((r, i) => ({ ...r, finished_at: ago(i * 2) })), now)).toBe(true)
  })

  it.each(['ok','unknown_state','degraded_order','rate_limited','timeout','server_error','credentials','invalid_json','invalid_identifier','degraded_integration'])('breaks the streak on %s', outcome => {
    expect(provesNotFoundStreak(history.map((r, i) => i === 2 ? { ...r, outcome } : r), now)).toBe(false)
  })

  it('does not query before seven prior failures and twelve hours or after a reset', async () => {
    const d = db(history)
    for (const r of [{ ...row, consecutive_failures: 6 }, { ...row, first_failure_at: ago(11) }, { ...row, first_failure_at: null }]) {
      expect(await earlyNotFoundAttention(d.admin, r, now, now)).toBe(false)
    }
    expect(d.from).not.toHaveBeenCalled()
  })

  it('bounds evidence to the current account, order, version and failure epoch', async () => {
    const d = db(history)
    expect(await earlyNotFoundAttention(d.admin, row, now, now)).toBe(true)
    expect(d.from).toHaveBeenCalledWith('order_shipment_polls')
    for (const pair of [['account_id','account'],['order_id','order'],['identifier_version',2],['applied',true]]) {
      expect(d.q.eq).toHaveBeenCalledWith(...pair)
    }
    expect(d.q.gte).toHaveBeenCalledWith('finished_at', row.first_failure_at)
    expect(d.q.lt).toHaveBeenCalledWith('started_at', now.toISOString())
    expect(d.q.limit).toHaveBeenCalledWith(7)
  })

  it('continues legacy polling if evidence is unavailable', async () => {
    expect(await earlyNotFoundAttention(db(null, { code: 'XX000' }).admin, row, now, now)).toBe(false)
    expect(await earlyNotFoundAttention(db([]).admin, row, now, now)).toBe(false)
  })
})
