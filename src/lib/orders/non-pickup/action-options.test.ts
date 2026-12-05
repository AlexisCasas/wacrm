import { describe, expect, it } from 'vitest'
import { availableNonPickupActions } from './action-options'

describe('F3 NR02 safety-gated manual action UI', () => {
  it('offers only legal non-physical, non-financial actions for open cases', () => {
    expect(availableNonPickupActions('in_review')).toEqual(['mark_offered', 'refer', 'start_return', 'resolve'])
    expect(availableNonPickupActions('offered')).toEqual(['refer', 'start_return', 'resolve'])
    expect(availableNonPickupActions('referred')).toEqual(['mark_offered', 'start_return', 'resolve'])
  })
  it('keeps return in transit blocked and lets returned cases close', () => {
    expect(availableNonPickupActions('in_return')).toEqual([])
    expect(availableNonPickupActions('returned')).toEqual(['resolve'])
  })
  it('cannot change solved cases, create cases, validate receipts or reopen cases', () => {
    expect(availableNonPickupActions(null)).toEqual([])
    expect(availableNonPickupActions('resolved')).toEqual([])
    for (const status of ['in_review','offered','referred','in_return','returned','resolved'] as const) {
      expect(availableNonPickupActions(status)).not.toContain('confirm_return')
      expect(availableNonPickupActions(status)).not.toContain('reopen')
    }
  })
})
