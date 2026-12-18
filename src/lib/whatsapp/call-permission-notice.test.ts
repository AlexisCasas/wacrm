import { describe, expect, it } from 'vitest'
import { buildCallPermissionNotice, callPermissionNoticeKind } from './call-permission-notice'

describe('call permission notice', () => {
  it('round-trips every kind through the stored marker', () => {
    const cases = [
      [{ response: 'accept', response_source: 'automatic' }, 'automatic'],
      [{ response: 'accept', response_source: 'user_action' }, 'accepted'],
      [{ response: 'reject' }, 'rejected'],
      [undefined, 'unknown'],
    ] as const
    for (const [reply, kind] of cases) {
      expect(callPermissionNoticeKind({ interactive_reply_id: buildCallPermissionNotice(reply).marker })).toBe(kind)
    }
  })

  it('does not treat a button tap or a plain message as a notice', () => {
    expect(callPermissionNoticeKind({ interactive_reply_id: 'opt_yes' })).toBeNull()
    expect(callPermissionNoticeKind({})).toBeNull()
  })
})
