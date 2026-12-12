import { describe, expect, it } from 'vitest'
import { availableNonPickupActions } from './action-options'

describe('F3-02 actions offered by the screen', () => {
  it('offers management actions on open cases', () => {
    expect(availableNonPickupActions('in_review', 'logistics')).toEqual(['mark_offered', 'refer', 'start_return', 'resolve'])
    expect(availableNonPickupActions('offered', 'logistics')).toEqual(['refer', 'start_return', 'resolve'])
    expect(availableNonPickupActions('referred', 'logistics')).toEqual(['mark_offered', 'refer', 'start_return', 'resolve'])
  })
  it('lets Logistics confirm the physical return and a Supervisor close it only as an exception', () => {
    expect(availableNonPickupActions('in_return', 'logistics')).toEqual(['confirm_return'])
    expect(availableNonPickupActions('in_return', 'supervisor')).toEqual(['resolve'])
    expect(availableNonPickupActions('returned', 'logistics')).toEqual(['resolve'])
  })
  it('reopens only as Supervisor and never offers anything without a case', () => {
    expect(availableNonPickupActions('resolved', 'logistics')).toEqual([])
    expect(availableNonPickupActions('resolved', 'supervisor')).toEqual(['reopen'])
    expect(availableNonPickupActions(null, 'supervisor')).toEqual([])
  })
})
