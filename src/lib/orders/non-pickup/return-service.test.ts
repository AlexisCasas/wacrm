import { describe, expect, it, vi } from 'vitest'
import type { AccountContext } from '@/lib/auth/account'
import { confirmNonPickupReturn } from './return-service'

vi.mock('./gate', () => ({ refuseNonPickup: vi.fn(async () => null) }))

const caseId = '11111111-2222-4333-8444-555555555555'
const jpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3])
const input = { fileName: 'foto.jpg', bytes: jpeg, expectedVersion: 4, requestKey: 'return_request_01', reason: 'Recibido', condition: 'intact' }

function deps(rpcResult: { data: unknown; error: unknown }) {
  const upload = vi.fn(async () => ({ error: null }))
  const remove = vi.fn(async () => ({ error: null }))
  const rpc = vi.fn(async () => rpcResult)
  const admin = { rpc, storage: { from: () => ({ upload, remove }) } }
  const maybeSingle = vi.fn(async () => ({ data: { order_id: 'order-1' }, error: null }))
  const ctx = {
    accountId: 'account-1', userId: 'user-1',
    supabase: { from: () => ({ select: () => ({ eq: () => ({ eq: () => ({ maybeSingle }) }) }) }) },
  } as unknown as AccountContext
  return { ctx, admin: admin as never, upload, remove, rpc }
}

describe('F3-02 physical return with evidence', () => {
  it('rejects a file whose bytes are not an image or PDF, before storing anything', async () => {
    const d = deps({ data: null, error: null })
    const result = await confirmNonPickupReturn(d.ctx, d.admin, caseId, { ...input, bytes: new Uint8Array([1, 2, 3]) })
    expect(result).toMatchObject({ ok: false, status: 415 })
    expect(d.upload).not.toHaveBeenCalled()
  })

  it('stores under the account and order of the case and keeps the file on success', async () => {
    const d = deps({ data: { ok: true, replayed: false, row_version: 5 }, error: null })
    expect(await confirmNonPickupReturn(d.ctx, d.admin, caseId, input)).toMatchObject({ ok: true, body: { row_version: 5 } })
    expect(d.upload).toHaveBeenCalledWith(
      expect.stringMatching(/^account-account-1\/orders\/order-1\/return-receipts\/[0-9a-f-]{36}\/foto\.jpg$/), jpeg,
      { contentType: 'image/jpeg', upsert: false },
    )
    expect(d.remove).not.toHaveBeenCalled()
  })

  it.each([
    [{ data: { ok: false, reason: 'invalid_transition' }, error: null }, 409],
    [{ data: { ok: false, reason: 'logistics_verifier_required' }, error: null }, 403],
    [{ data: null, error: { code: '42501' } }, 403],
  ])('removes the upload when the database refuses', async (answer, status) => {
    const d = deps(answer)
    expect(await confirmNonPickupReturn(d.ctx, d.admin, caseId, input)).toMatchObject({ ok: false, status })
    expect(d.remove).toHaveBeenCalledTimes(1)
  })

  it('keeps the file when the outcome is unknown, and drops the duplicate of a retried request', async () => {
    const unknown = deps({ data: null, error: { message: 'fetch failed' } })
    expect(await confirmNonPickupReturn(unknown.ctx, unknown.admin, caseId, input)).toMatchObject({ ok: false, status: 500 })
    expect(unknown.remove).not.toHaveBeenCalled()
    const retry = deps({ data: { ok: true, replayed: true, row_version: 5, receipt_id: 'first' }, error: null })
    expect(await confirmNonPickupReturn(retry.ctx, retry.admin, caseId, input)).toMatchObject({ ok: true, body: { replayed: true } })
    expect(retry.remove).toHaveBeenCalledTimes(1)
  })
})
