import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import { agencyPresentation } from './agency-presentation'
import { readListTrackingAgency } from './list-tracking-agency'

describe('agencyPresentation', () => {
  it('Shalom keeps today\'s presentation', () => {
    expect(agencyPresentation({ agency: 'Shalom', tracking: { mode: 'shalom' } })).toEqual({ kind: 'shalom', agency: 'Shalom' })
  })
  it('manual Olva: tracking primary, commercial Shalom secondary', () => {
    expect(agencyPresentation({ agency: 'Shalom', tracking: { mode: 'manual', name: 'Olva' } }))
      .toEqual({ kind: 'manual', tracking: 'Olva', commercial: 'Shalom' })
  })
  it('manual with the same commercial agency shows no secondary line', () => {
    expect(agencyPresentation({ agency: 'olva ', tracking: { mode: 'manual', name: 'Olva' } }))
      .toEqual({ kind: 'manual', tracking: 'Olva', commercial: null })
  })
  it('other manual agency (Marvisur)', () => {
    expect(agencyPresentation({ agency: 'Olva', tracking: { mode: 'manual', name: 'Marvisur' } }))
      .toEqual({ kind: 'manual', tracking: 'Marvisur', commercial: 'Olva' })
  })
  it('unknown tracking never shows an agency', () => {
    expect(agencyPresentation({ agency: 'Shalom', tracking: null })).toEqual({ kind: 'unknown' })
    expect(agencyPresentation({ agency: 'Shalom' })).toEqual({ kind: 'unknown' })
  })
})

function fake(result: { data: unknown; error: unknown }) {
  const calls: Array<[string, unknown]> = []
  const chain: Record<string, unknown> = {}
  chain.select = vi.fn(() => chain)
  chain.eq = vi.fn((c: string, v: unknown) => { calls.push([c, v]); return chain })
  chain.in = vi.fn((c: string, v: unknown) => { calls.push([c, v]); return Promise.resolve(result) })
  const from = vi.fn(() => chain)
  return { sb: { from } as unknown as SupabaseClient, from, calls }
}

describe('readListTrackingAgency', () => {
  it('one query for the whole page, account-filtered; no row = shalom', async () => {
    const f = fake({ data: [{ order_id: 'a', tracking_mode: 'manual', manual_agency_name: ' Olva ' }, { order_id: 'b', tracking_mode: 'shalom', manual_agency_name: null }], error: null })
    const m = await readListTrackingAgency(f.sb, 'acc', ['a', 'b', 'c'])
    expect(f.from).toHaveBeenCalledTimes(1)
    expect(f.calls).toEqual([['account_id', 'acc'], ['order_id', ['a', 'b', 'c']]])
    expect(m.get('a')).toEqual({ mode: 'manual', name: 'Olva' })
    expect(m.get('b')).toEqual({ mode: 'shalom' })
    expect(m.get('c')).toEqual({ mode: 'shalom' })
  })
  it('lookup failure yields unknown for every order, not Shalom', async () => {
    const f = fake({ data: null, error: { code: 'X' } })
    const m = await readListTrackingAgency(f.sb, 'acc', ['a', 'b'])
    expect([m.get('a'), m.get('b')]).toEqual([null, null])
  })
  it('does not query for an empty page', async () => {
    const f = fake({ data: [], error: null })
    expect((await readListTrackingAgency(f.sb, 'acc', [])).size).toBe(0)
    expect(f.from).not.toHaveBeenCalled()
  })
})
