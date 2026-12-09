import { describe, expect, it, vi } from 'vitest'

import type { AccountContext } from '@/lib/auth/account'

import { identifyCandidatesNow, IDENTIFY_BATCH } from './identify'

const ctx = { accountId: 'acc', userId: 'user' } as unknown as AccountContext

describe('F3-04A: candidates are looked for only when asked', () => {
  it('evaluates one order per call and counts only new candidates', async () => {
    const rpc = vi.fn(async (name: string, args: { p_order?: string }) => {
      if (name === 'list_recovery_identification_targets') return { data: [{ order_id: 'a' }, { order_id: 'b' }, { order_id: 'c' }], error: null }
      if (args.p_order === 'c') return { data: null, error: { code: '55P03' } }
      return { data: { ok: true, candidates: [{ created: args.p_order === 'a' }] }, error: null }
    })
    const out = await identifyCandidatesNow(ctx, { rpc } as never)
    expect(out).toMatchObject({ ok: true, body: { evaluated: 2, created: 1, failed: 1, more: false } })
    expect(rpc).toHaveBeenNthCalledWith(1, 'list_recovery_identification_targets', { p_account: 'acc', p_actor: 'user', p_limit: IDENTIFY_BATCH })
    expect(rpc).toHaveBeenCalledTimes(4)
  })

  it('stops at the gate of the database and identifies nothing', async () => {
    const rpc = vi.fn(async () => ({ data: null, error: { code: '42501', message: 'feature_disabled' } }))
    expect(await identifyCandidatesNow(ctx, { rpc } as never)).toMatchObject({ ok: false, status: 403 })
    expect(rpc).toHaveBeenCalledTimes(1)
  })
})
