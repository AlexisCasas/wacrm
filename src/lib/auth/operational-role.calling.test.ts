import { describe, expect, it } from 'vitest'
import { canAnswerWhatsAppCalls, canOperateWhatsAppCalling, canReceiveIncomingCall } from '@/lib/auth/operational-role'
import type { AccountRole } from '@/lib/auth/roles'

describe('CALL-RBAC-01 operator policy', () => {
  const allowed: Array<[AccountRole, 'logistics' | 'supervisor']> = [
    ['owner', 'logistics'],
    ['admin', 'logistics'],
    ['agent', 'logistics'],
    ['owner', 'supervisor'],
    ['admin', 'supervisor'],
    ['agent', 'supervisor'],
  ]
  it.each(allowed)('allows technical %s AND operational %s', (account, area) => {
    expect(canOperateWhatsAppCalling(account, area)).toBe(true)
  })

  const denied: Array<[AccountRole | null, 'commercial' | null | 'logistics' | 'supervisor']> = [
    ['owner', 'commercial'],
    ['admin', 'commercial'],
    ['agent', 'commercial'],
    ['viewer', 'commercial'],
    ['viewer', 'logistics'],
    ['viewer', 'supervisor'],
    ['agent', null],
    ['admin', null],
    ['owner', null],
    [null, 'logistics'],
    [null, 'supervisor'],
  ]
  it.each(denied)('rejects technical %s / operational %s', (account, area) => {
    expect(canOperateWhatsAppCalling(account, area)).toBe(false)
  })
  it('rejects unexpected values without a technical-owner bypass', () => {
    expect(canOperateWhatsAppCalling('root' as AccountRole, 'supervisor')).toBe(false)
    expect(canOperateWhatsAppCalling('owner', 'SUPERvisor' as 'supervisor')).toBe(false)
    expect(canOperateWhatsAppCalling('admin', undefined)).toBe(false)
  })
})

describe('CALL-ROUTE-01 incoming recipient policy', () => {
  it.each([
    ['commercial', 'commercial', true], ['commercial', 'logistics', false], ['commercial', null, false],
    ['logistics', 'commercial', false], ['logistics', 'logistics', true], ['logistics', null, true],
    ['supervisor', 'commercial', true], ['supervisor', 'logistics', true], ['supervisor', null, true],
  ] as const)('area %s on route %s → %s', (area, route, expected) => {
    expect(canReceiveIncomingCall('agent', area, route)).toBe(expected)
  })
  it('never admits viewers or members without an area', () => {
    for (const route of ['commercial', 'logistics', null]) {
      expect(canReceiveIncomingCall('viewer', 'supervisor', route)).toBe(false)
      expect(canReceiveIncomingCall('owner', null, route)).toBe(false)
    }
    expect(canAnswerWhatsAppCalls('agent', 'commercial')).toBe(true)
    expect(canAnswerWhatsAppCalls('viewer', 'commercial')).toBe(false)
  })
})
