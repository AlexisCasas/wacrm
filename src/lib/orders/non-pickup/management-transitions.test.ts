import { describe, expect, it } from 'vitest'
import { evaluateNonPickupTransition, type NonPickupTransitionRequest } from './management-transitions'

const receipt = '4a1c69f4-7098-4b66-90c2-6268ab992070'
const base: NonPickupTransitionRequest = {
  current: 'in_review', action: 'mark_offered', area: 'logistics', reason: 'Caso revisado',
}
const go = (over: Partial<NonPickupTransitionRequest>) => evaluateNonPickupTransition({ ...base, ...over })

describe('F3-NR-02: management transitions are independent from order and financial state', () => {
  it('lets Logistics operators offer, refer and start a tracked return', () => {
    expect(go({ action: 'mark_offered' })).toEqual({ ok: true, to: 'offered', requiresEvent: true })
    expect(go({ action: 'refer' })).toEqual({ ok: true, to: 'referred', requiresEvent: true })
    expect(go({ action: 'start_return' })).toEqual({ ok: true, to: 'in_return', requiresEvent: true })
    expect(go({ current: 'offered', action: 'refer' })).toMatchObject({ ok: true, to: 'referred' })
    expect(go({ current: 'referred', action: 'mark_offered' })).toMatchObject({ ok: true, to: 'offered' })
  })

  it('only Logistics may confirm a return and only with a physical evidence ID', () => {
    expect(go({ current: 'in_return', action: 'confirm_return', physicalReceiptId: receipt }))
      .toEqual({ ok: true, to: 'returned', requiresEvent: true })
    expect(go({ current: 'in_return', action: 'confirm_return', area: 'supervisor', physicalReceiptId: receipt }))
      .toEqual({ ok: false, reason: 'logistics_verifier_required' })
    expect(go({ current: 'in_return', action: 'confirm_return' }))
      .toEqual({ ok: false, reason: 'physical_evidence_required' })
    expect(go({ current: 'offered', action: 'confirm_return', physicalReceiptId: receipt }))
      .toEqual({ ok: false, reason: 'invalid_transition' })
  })

  it('keeps return-in-transit active and prevents its premature resolution', () => {
    expect(go({ current: 'in_return', action: 'resolve' })).toEqual({ ok: false, reason: 'invalid_transition' })
    expect(go({ current: 'returned', action: 'resolve' })).toEqual({ ok: true, to: 'resolved', requiresEvent: true })
    expect(go({ current: 'offered', action: 'resolve' })).toEqual({ ok: true, to: 'resolved', requiresEvent: true })
  })

  it('lets only a Supervisor close a return still in transit, and lets a referred case change hands', () => {
    expect(go({ current: 'in_return', action: 'resolve', area: 'supervisor' })).toMatchObject({ ok: true, to: 'resolved' })
    expect(go({ current: 'in_return', action: 'mark_offered', area: 'supervisor' })).toEqual({ ok: false, reason: 'invalid_transition' })
    expect(go({ current: 'referred', action: 'refer' })).toMatchObject({ ok: true, to: 'referred' })
  })

  it('requires a Supervisor to reopen a resolved case with an explanation', () => {
    expect(go({ current: 'resolved', action: 'reopen', area: 'logistics' }))
      .toEqual({ ok: false, reason: 'supervisor_required' })
    expect(go({ current: 'resolved', action: 'reopen', area: 'supervisor' }))
      .toEqual({ ok: true, to: 'in_review', requiresEvent: true })
    expect(go({ current: 'referred', action: 'reopen', area: 'supervisor' }))
      .toEqual({ ok: false, reason: 'invalid_transition' })
    expect(go({ current: 'resolved', action: 'mark_offered' }))
      .toEqual({ ok: false, reason: 'invalid_transition' })
  })

  it('refuses empty reasons, repeated transitions and illegal unknown actions/states', () => {
    expect(go({ reason: '   ' })).toEqual({ ok: false, reason: 'reason_required' })
    expect(go({ current: 'offered', action: 'mark_offered' }))
      .toEqual({ ok: false, reason: 'invalid_transition' })
    expect(go({ current: null, action: 'resolve' })).toEqual({ ok: false, reason: 'invalid_state' })
    expect(go({ current: null, action: 'mark_offered' })).toEqual({ ok: false, reason: 'invalid_state' })
    expect(go({ current: null, action: 'start_return' })).toEqual({ ok: false, reason: 'invalid_state' })
    expect(go({ current: 'lost' as NonPickupTransitionRequest['current'] }))
      .toEqual({ ok: false, reason: 'invalid_state' })
    expect(go({ action: 'refund' as NonPickupTransitionRequest['action'] }))
      .toEqual({ ok: false, reason: 'invalid_action' })
  })

  it('cannot turn a returned item into an offer or start a second return', () => {
    expect(go({ current: 'returned', action: 'mark_offered' })).toEqual({ ok: false, reason: 'invalid_transition' })
    expect(go({ current: 'returned', action: 'start_return' })).toEqual({ ok: false, reason: 'invalid_transition' })
  })

  it('has no side effects or ability to refund, change Shalom, authorize resale or reserve stock', () => {
    const input = Object.freeze({ ...base })
    expect(evaluateNonPickupTransition(input)).toEqual({ ok: true, to: 'offered', requiresEvent: true })
    expect(input.current).toBe('in_review')
    expect(input.action).toBe('mark_offered')
  })
})
