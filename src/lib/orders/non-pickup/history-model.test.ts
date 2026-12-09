import { describe, expect, it } from 'vitest'
import { projectNonPickupTimeline, type NonPickupStoredEvent } from './history-model'

const CASE_ID = 'synthetic-case'
const events: NonPickupStoredEvent[] = [
  { case_id: CASE_ID, version: 1, action: 'opened', from_status: null, to_status: 'in_review',
    actor_user_id: 'operator-id-a', actor_area: 'logistics', actor_name: 'Operador', assigned_name: null, reason: 'Iniciado por seguimiento',
    created_at: '2026-12-05T10:00:00Z' },
  { case_id: CASE_ID, version: 2, action: 'mark_offered', from_status: 'in_review', to_status: 'offered',
    actor_user_id: 'operator-id-b', actor_area: 'logistics', actor_name: 'Operador', assigned_name: null, reason: 'Oferta gestionada',
    created_at: '2026-12-05T10:02:00Z' },
  { case_id: CASE_ID, version: 3, action: 'resolve', from_status: 'offered', to_status: 'resolved',
    actor_user_id: 'operator-id-b', actor_area: 'supervisor', actor_name: 'Supervisora', assigned_name: null, reason: 'Atendido',
    created_at: '2026-12-05T10:05:00Z' },
]

describe('F3-NR-02: timeline summary for the shared Logistics workflow', () => {
  it('shows accountable actions with monotonic versions, without exposing user identifiers', () => {
    const result = projectNonPickupTimeline(events, CASE_ID)
    expect(result.ok).toBe(true)
    if (!result.ok) return
    expect(result.latestVersion).toBe(3)
    expect(result.items.map(e => [e.action, e.to_status, e.actor_area])).toEqual([
      ['opened', 'in_review', 'logistics'],
      ['mark_offered', 'offered', 'logistics'],
      ['resolve', 'resolved', 'supervisor'],
    ])
    expect(JSON.stringify(result.items)).not.toContain('operator-id-')
  })

  it('rejects duplicate, skipped and nonmonotonic event versions', () => {
    for (const version of [1, 4, 0, -1, 2.5]) {
      const mutated = [...events.slice(0, 2), { ...events[2], version }]
      expect(projectNonPickupTimeline(mutated, CASE_ID)).toEqual({ ok: false, reason: 'invalid_history' })
    }
  })

  it('refuses cross-case and impossible status history rather than mixing records', () => {
    expect(projectNonPickupTimeline([{ ...events[0], case_id: 'another-case' }], CASE_ID).ok).toBe(false)
    expect(projectNonPickupTimeline([events[0], { ...events[1], from_status: 'returned' }], CASE_ID).ok).toBe(false)
    expect(projectNonPickupTimeline([{ ...events[0], reason: ' ' }], CASE_ID).ok).toBe(false)
  })

  it('does not treat a state transition as a financial action', () => {
    const projected = projectNonPickupTimeline(events, CASE_ID)
    expect(JSON.stringify(projected)).not.toMatch(/refund|payment|resale|dni|phone/i)
    expect(Object.keys(events[0])).toContain('actor_user_id')
    expect(events[0].actor_user_id).toBe('operator-id-a')
  })

  it('rejects oversized input and exposes nothing for an invalid case', () => {
    expect(projectNonPickupTimeline([], '')).toEqual({ ok: false, reason: 'invalid_history' })
    expect(projectNonPickupTimeline(Array(51).fill(events[0]), CASE_ID)).toEqual({ ok: false, reason: 'invalid_history' })
  })
})
