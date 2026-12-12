import { describe, expect, it, vi } from 'vitest'

import { canConfigurePaymentMarker, markPaymentPendingForQuickReply } from './quick-reply-payment-marker'

const QR = '11111111-1111-4111-8111-111111111111'
const ACC = '22222222-2222-4222-8222-222222222222'
const CONV = '33333333-3333-4333-8333-333333333333'

function fake(row: Record<string, unknown> | null, opts: { lookupError?: boolean; writeError?: boolean; throwOnWrite?: boolean } = {}) {
  const upserts: unknown[] = []
  const eqs: Array<[string, unknown]> = []
  const admin = {
    from: (table: string) => table === 'quick_replies'
      ? { select: () => { const q = { eq: (c: string, v: unknown) => { eqs.push([c, v]); return q }, maybeSingle: async () => opts.lookupError ? { data: null, error: { message: 'x' } } : { data: row, error: null } }; return q } }
      : { upsert: async (v: unknown, o: unknown) => { if (opts.throwOnWrite) throw new Error('boom'); upserts.push([v, o]); return { error: opts.writeError ? { message: 'w' } : null } } },
  }
  return { admin: admin as never, upserts, eqs }
}
const base = { accountId: ACC, conversationId: CONV, quickReplyId: QR, messageType: 'text', sentText: 'Yape 999' }
const flagged = { id: QR, kind: 'text', content_text: 'Yape 999 ', mark_payment_pending: true }

describe('markPaymentPendingForQuickReply', () => {
  it('writes the 24 h marker for an approved, unedited quick reply', async () => {
    const f = fake(flagged)
    const now = new Date('2026-12-05T10:00:00Z')
    expect(await markPaymentPendingForQuickReply(f.admin, { ...base, now })).toBe('marked')
    expect(f.upserts).toEqual([[{ account_id: ACC, conversation_id: CONV, sent_at: now.toISOString(), expires_at: '2026-12-06T10:00:00.000Z' }, { onConflict: 'account_id,conversation_id' }]])
    expect(f.eqs).toContainEqual(['account_id', ACC])
  })
  it.each([
    ['unflagged', { ...flagged, mark_payment_pending: false }, base],
    ['edited text', flagged, { ...base, sentText: 'Yape 999 gracias' }],
    ['other account / unknown id', null, base],
    ['interactive kind', { ...flagged, kind: 'interactive' }, base],
    ['non text message', flagged, { ...base, messageType: 'template' }],
    ['invalid id', flagged, { ...base, quickReplyId: 'nope' }],
    ['no id', flagged, { ...base, quickReplyId: undefined }],
  ])('does not mark: %s', async (_n, row, input) => {
    const f = fake(row as never)
    expect(await markPaymentPendingForQuickReply(f.admin, input as never)).toBe('skipped')
    expect(f.upserts).toHaveLength(0)
  })
  it('never throws: lookup error, write error and exception all report failed', async () => {
    const quiet = vi.spyOn(console, 'error').mockImplementation(() => {})
    expect(await markPaymentPendingForQuickReply(fake(flagged, { lookupError: true }).admin, base)).toBe('failed')
    expect(await markPaymentPendingForQuickReply(fake(flagged, { writeError: true }).admin, base)).toBe('failed')
    expect(await markPaymentPendingForQuickReply(fake(flagged, { throwOnWrite: true }).admin, base)).toBe('failed')
    quiet.mockRestore()
  })
})

describe('canConfigurePaymentMarker', () => {
  const adminWith = (role: string | null) => ({ from: () => ({ select: () => ({ eq: () => ({ eq: () => ({ maybeSingle: async () => ({ data: role ? { operational_role: role } : null }) }) }) }) }) }) as never
  const ctx = (role: string) => ({ accountId: ACC, userId: 'u', role })
  it('owner/admin yes; operational supervisor yes; agent with other or no operational role no', async () => {
    expect(await canConfigurePaymentMarker(adminWith(null), ctx('owner'))).toBe(true)
    expect(await canConfigurePaymentMarker(adminWith(null), ctx('admin'))).toBe(true)
    expect(await canConfigurePaymentMarker(adminWith('supervisor'), ctx('agent'))).toBe(true)
    for (const r of ['commercial', 'logistics', null]) expect(await canConfigurePaymentMarker(adminWith(r), ctx('agent'))).toBe(false)
  })
})
