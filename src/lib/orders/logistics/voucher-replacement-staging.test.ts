import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { sha256Hex } from '@/lib/orders/logistics/files'
import { stageReplacementCandidate } from '@/lib/orders/logistics/voucher-replacement-staging'

const accountId = '11111111-1111-4111-8111-111111111111'
const userId = '22222222-2222-4222-8222-222222222222'
const orderId = '33333333-3333-4333-8333-333333333333'
const candidateId = '44444444-4444-4444-8444-444444444444'
const bytes = new Uint8Array([37, 80, 68, 70, 45, 49, 46, 55, 10, 116, 101, 115, 116])

const payload = () => ({
  orderId, fileName: 'voucher.pdf', requestKey: 'vr02-test-1',
  reason: 'not_found', bytes,
})

function fakeAdmin(options: { existing?: boolean; rejected?: boolean } = {}) {
  const upload = vi.fn(async () => ({ error: null }))
  const remove = vi.fn(async () => ({ error: null }))
  const rpc = vi.fn(async () => ({
    data: options.rejected
      ? { ok: false, reason: 'pending_exists' }
      : { ok: true, created: true, candidate_id: candidateId },
    error: null,
  }))
  const eq = vi.fn()
  const select = vi.fn()
  const maybeSingle = vi.fn()
  const query = { eq, select, maybeSingle }
  eq.mockReturnValue(query)
  select.mockReturnValue(query)
  if (options.existing) {
    maybeSingle.mockResolvedValueOnce({
      data: { id: candidateId, order_id: orderId, reason: 'not_found', content_hash: sha256Hex(bytes) },
      error: null,
    })
  } else {
    maybeSingle.mockResolvedValueOnce({ data: null, error: null })
  }
  maybeSingle.mockResolvedValue({
    data: { id: candidateId, order_id: orderId, reason: 'not_found', original_filename: 'voucher.pdf', status: 'pending_review', created_at: '2026-12-08T00:00:00Z' },
    error: null,
  })
  const from = vi.fn((name: string) => {
    if (name !== 'order_voucher_replacement_candidates') throw new Error('unexpected DB access: ' + name)
    return query
  })
  return {
    db: { from, rpc, storage: { from: vi.fn(() => ({ upload, remove })) } } as unknown as SupabaseClient,
    upload, remove, rpc, from,
  }
}

describe('SHALOM-VR-02 isolated candidate staging', () => {
  it('stages in a private bucket and dedicated table without touching the live order', async () => {
    const f = fakeAdmin()
    const r = await stageReplacementCandidate({ accountId, userId }, f.db, payload(), () => candidateId)
    expect(r.ok).toBe(true)
    expect(f.upload).toHaveBeenCalledTimes(1)
    expect(f.rpc).toHaveBeenCalledWith('stage_shalom_voucher_replacement', expect.objectContaining({
      p_account: accountId, p_actor: userId, p_order: orderId,
      p_candidate_id: candidateId, p_reason: 'not_found',
    }))
    expect(f.from).toHaveBeenCalledWith('order_voucher_replacement_candidates')
    expect(f.remove).not.toHaveBeenCalled()
  })

  it('does not upload or call RPC again for a recorded identical request key', async () => {
    const f = fakeAdmin({ existing: true })
    const r = await stageReplacementCandidate({ accountId, userId }, f.db, payload(), () => candidateId)
    expect(r.ok).toBe(true)
    if (r.ok) expect(r.body.created).toBe(false)
    expect(f.upload).not.toHaveBeenCalled()
    expect(f.rpc).not.toHaveBeenCalled()
  })

  it('cleans up private storage if SQL refuses to stage a second candidate', async () => {
    const f = fakeAdmin({ rejected: true })
    const r = await stageReplacementCandidate({ accountId, userId }, f.db, payload(), () => candidateId)
    expect(r.ok).toBe(false)
    if (!r.ok) expect(r.error).toBe('pending_exists')
    expect(f.remove).toHaveBeenCalledTimes(1)
  })

  it('never accepts an invalid or empty file', async () => {
    const f = fakeAdmin()
    const bad = { ...payload(), bytes: new Uint8Array([1, 2, 3]) }
    const r = await stageReplacementCandidate({ accountId, userId }, f.db, bad, () => candidateId)
    expect(r.ok).toBe(false)
    expect(f.upload).not.toHaveBeenCalled()
    expect(f.rpc).not.toHaveBeenCalled()
  })
})
