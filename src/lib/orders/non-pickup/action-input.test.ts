import { describe, expect, it } from 'vitest'
import { parseNonPickupAction } from './action-input'

const valid = {
  action: 'refer', expected_version: 2, request_key: 'retry_safe_001',
  reason: 'Derivado al responsable', assignee_user_id: '4a1c69f4-7098-4b66-90c2-6268ab992070',
}
const colleague = '4a1c69f4-7098-4b66-90c2-6268ab992070'
const parse = (more: Record<string, unknown>) => parseNonPickupAction({ ...valid, ...more })

describe('F3-NR-02: strict action payload before the future server-side RPC', () => {
  it('accepts only a versioned, idempotent operation with a reason', () => {
    expect(parseNonPickupAction(valid)).toEqual({ ok: true, input: {
      action: 'refer', expectedVersion: 2, requestKey: 'retry_safe_001',
      reason: 'Derivado al responsable', assigneeUserId: colleague,
    } })
  })
  it('requires a colleague ONLY to refer, and never confirms a physical return without its file', () => {
    expect(parse({ assignee_user_id: undefined })).toEqual({ ok: false, reason: 'invalid_assignee' })
    expect(parse({ assignee_user_id: 'someone' })).toEqual({ ok: false, reason: 'invalid_assignee' })
    expect(parse({ action: 'resolve' })).toEqual({ ok: false, reason: 'invalid_assignee' })
    expect(parse({ action: 'resolve', assignee_user_id: undefined }).ok).toBe(true)
    expect(parse({ action: 'confirm_return', assignee_user_id: undefined })).toEqual({ ok: false, reason: 'invalid_action' })
  })
  it.each(['account_id', 'actor_user_id', 'operational_role', 'amount', 'refund', 'inventory', 'status'])(
    'rejects unauthorized client-supplied %s', key => {
      expect(parse({ [key]: 'spoofed' })).toEqual({ ok: false, reason: 'invalid_body' })
    },
  )
  it('rejects missing, fractional, negative or overflowing versions', () => {
    for (const version of [0, -1, 1.5, Number.MAX_SAFE_INTEGER + 1, '2', null]) {
      expect(parse({ expected_version: version })).toEqual({ ok: false, reason: 'invalid_version' })
    }
  })
  it('refuses unsuitable idempotency keys, unsupported operations and blank reasons', () => {
    expect(parse({ request_key: 'bad' })).toEqual({ ok: false, reason: 'invalid_key' })
    expect(parse({ request_key: 'x'.repeat(101) })).toEqual({ ok: false, reason: 'invalid_key' })
    expect(parse({ request_key: 'has spaces' })).toEqual({ ok: false, reason: 'invalid_key' })
    expect(parse({ action: 'refund' })).toEqual({ ok: false, reason: 'invalid_action' })
    expect(parse({ reason: '   ' })).toEqual({ ok: false, reason: 'invalid_reason' })
    expect(parse({ reason: 'x'.repeat(501) })).toEqual({ ok: false, reason: 'invalid_reason' })
    expect(parseNonPickupAction([])).toEqual({ ok: false, reason: 'invalid_body' })
  })
  it('never mutates the request', () => {
    const original = Object.freeze({ ...valid })
    expect(parseNonPickupAction(original).ok).toBe(true)
    expect(original).toEqual(valid)
  })
})
