import { describe, expect, it } from 'vitest'
import { NON_PICKUP_MAX_PAGE_LIMIT, parseNonPickupListQuery } from './list-query'

const uuid = '11111111-2222-4333-8444-555555555555'
const parse = (q = '') => parseNonPickupListQuery(new URLSearchParams(q))
const none = { status: null, assignee: null, carrier: null, search: null, from: null, to: null }

describe('F3-NR-04: strict query contract for a future paginated read API', () => {
  it('defaults to active and a bounded page without a client-supplied account', () => {
    expect(parse()).toEqual({ ok: true, filter: 'active', limit: 25, cursor: null, ...none })
  })

  it.each(['active', 'review_offer', 'abandonment_review', 'resolved', 'requires_review'])(
    'allows the published %s view', filter => {
      expect(parse(`filter=${filter}&limit=50&cursor=${uuid}`)).toEqual({
        ok: true, filter, limit: NON_PICKUP_MAX_PAGE_LIMIT, cursor: uuid, ...none,
      })
    },
  )

  it.each(['0', '51', '999', '-1', '01', '1.5', 'Infinity', 'abc', ''])(
    'rejects invalid page size: %s', limit => {
      expect(parse(`limit=${encodeURIComponent(limit)}`)).toEqual({ ok: false, reason: 'invalid_limit' })
    },
  )

  it('rejects unknown view values and arbitrary cursor strings', () => {
    expect(parse('filter=everything')).toEqual({ ok: false, reason: 'invalid_filter' })
    expect(parse('cursor=not-an-id')).toEqual({ ok: false, reason: 'invalid_cursor' })
  })

  it.each([
    'account_id=foreign', 'role=supervisor', 'actor=another',
    'now=2026-01-01', 'offset=200000', 'filter=active&filter=resolved',
    'limit=5&limit=20', 'cursor=',
  ])('does not accept client-controlled identity, fake clocks or ambiguous parameters: %s', q => {
    expect(parse(q).ok).toBe(false)
  })
})
