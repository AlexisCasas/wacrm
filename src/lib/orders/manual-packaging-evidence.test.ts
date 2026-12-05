import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { dbManualHeaderSource, uploadManualPackagingEvidence } from './manual-packaging-evidence'

const accountId = '11111111-1111-4111-8111-111111111111'
const userId = '22222222-2222-4222-8222-222222222222'
const orderId = '33333333-3333-4333-8333-333333333333'
const jpeg = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3])
const png = new Uint8Array([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 1])
const pdf = new TextEncoder().encode('%PDF-1.4 x')
const webp = new Uint8Array([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50])

function setup(mode: unknown = { tracking_mode: 'manual' }) {
  const chain: Record<string, unknown> = {}
  const maybeSingle = vi.fn()
    .mockResolvedValueOnce({ data: mode, error: null })      // tracking mode
    .mockResolvedValueOnce({ data: null, error: null })      // no prior request key
  for (const k of ['select', 'eq']) chain[k] = vi.fn(() => chain)
  chain.maybeSingle = maybeSingle
  const supabase = { from: vi.fn(() => chain) } as unknown as SupabaseClient
  const upload = vi.fn().mockResolvedValue({ error: null })
  const remove = vi.fn().mockResolvedValue({})
  const rpc = vi.fn().mockResolvedValue({ data: { ok: false, reason: 'manual_packaging_not_started' }, error: null })
  const admin = { rpc, storage: { from: vi.fn(() => ({ upload, remove })) } } as unknown as SupabaseClient
  const ctx = { accountId, userId, supabase } as unknown as LogisticsCaller
  return { ctx, admin, upload, remove, rpc }
}
const input = (bytes: Uint8Array) => ({ orderId, requestKey: 'qa-photo-001', fileName: 'x.jpg', bytes })

describe('manual packaging evidence upload (synthetic, no network)', () => {
  it.each([['pdf', pdf], ['webp', webp], ['text', new TextEncoder().encode('hello')]])(
    'rejects %s content before touching storage', async (_n, bytes) => {
      const a = setup()
      const r = await uploadManualPackagingEvidence(a.ctx, a.admin, input(bytes))
      expect(r).toMatchObject({ ok: false, status: 415, error: 'unsupported_file_type' })
      expect(a.upload).not.toHaveBeenCalled()
    })
  it('rejects empty files and bad keys', async () => {
    const a = setup()
    expect(await uploadManualPackagingEvidence(a.ctx, a.admin, input(new Uint8Array()))).toMatchObject({ status: 400 })
    expect(await uploadManualPackagingEvidence(a.ctx, a.admin, { ...input(jpeg), requestKey: 'bad key!' })).toMatchObject({ status: 400 })
  })
  it('requires manual mode (Shalom orders are refused)', async () => {
    const a = setup({ tracking_mode: 'shalom' })
    const r = await uploadManualPackagingEvidence(a.ctx, a.admin, input(jpeg))
    expect(r).toMatchObject({ ok: false, status: 409, error: 'manual_mode_required' })
    expect(a.upload).not.toHaveBeenCalled()
  })
  it.each([['jpeg', jpeg], ['png', png]])('stores %s privately under account/order and cleans up when the RPC refuses', async (_n, bytes) => {
    const a = setup()
    const r = await uploadManualPackagingEvidence(a.ctx, a.admin, input(bytes))
    expect(r).toMatchObject({ ok: false, status: 409, error: 'manual_packaging_not_started' })
    const path = a.upload.mock.calls[0]?.[0] as string
    expect(path.startsWith(`account-${accountId}/orders/${orderId}/manual-packaging-evidence/`)).toBe(true)
    expect(a.remove).toHaveBeenCalledWith([path])
  })
})

describe('dbManualHeaderSource', () => {
  const evId = '66666666-6666-4666-8666-666666666666'
  const cycleStart = '2026-12-05T10:00:00.000Z'
  function adminFor(opts: { packaging: unknown; photo: unknown; photoError?: unknown }) {
    const calls: Array<[string, string, unknown]> = []
    const from = vi.fn((table: string) => {
      const chain: Record<string, unknown> = {}
      chain.select = vi.fn(() => chain)
      chain.eq = vi.fn((c: string, v: unknown) => { calls.push([table, c, v]); return chain })
      chain.maybeSingle = vi.fn().mockResolvedValue(table === 'order_manual_carrier_packaging'
        ? { data: opts.packaging, error: null }
        : { data: opts.photo, error: opts.photoError ?? null })
      return chain
    })
    return { admin: { from } as unknown as SupabaseClient, from, calls }
  }
  const photo = (created_at: string) => ({ account_id: accountId, order_id: orderId, storage_bucket: 'order-docs', storage_path: 'p', mime_type: 'image/jpeg', created_at })
  it('filters by account, order AND the selected photo id, inside the current cycle', async () => {
    const a = adminFor({ packaging: { status: 'packing', started_at: cycleStart }, photo: photo('2026-12-05T10:05:00.000Z') })
    const doc = await dbManualHeaderSource(a.admin, accountId, orderId, evId)
    expect(doc?.mime_type).toBe('image/jpeg')
    expect(a.calls.filter(([t]) => t === 'order_manual_packaging_evidence').map(([, c, v]) => [c, v]))
      .toEqual([['account_id', accountId], ['order_id', orderId], ['id', evId]])
    expect(a.from).toHaveBeenCalledWith('order_manual_packaging_evidence')
  })
  it('a photo from an earlier packaging cycle is history and is never usable as a header', async () => {
    const a = adminFor({ packaging: { status: 'packing', started_at: cycleStart }, photo: photo('2026-12-05T09:59:59.000Z') })
    expect(await dbManualHeaderSource(a.admin, accountId, orderId, evId)).toBeNull()
  })
  it('no photo is usable while packaging is not open (restarted, processed or never started)', async () => {
    for (const packaging of [{ status: 'restarted', started_at: cycleStart }, { status: 'processed', started_at: cycleStart }, null]) {
      const a = adminFor({ packaging, photo: photo('2026-12-05T10:05:00.000Z') })
      expect(await dbManualHeaderSource(a.admin, accountId, orderId, evId)).toBeNull()
    }
  })
  it('returns null without an id, on error, or when there is no row', async () => {
    const admin = { from: vi.fn() } as unknown as SupabaseClient
    expect(await dbManualHeaderSource(admin, accountId, orderId)).toBeNull()
    expect(admin.from).not.toHaveBeenCalled()
    const e = adminFor({ packaging: { status: 'packing', started_at: cycleStart }, photo: null, photoError: { code: 'x' } })
    expect(await dbManualHeaderSource(e.admin, accountId, orderId, evId)).toBeNull()
    const n = adminFor({ packaging: { status: 'packing', started_at: cycleStart }, photo: null })
    expect(await dbManualHeaderSource(n.admin, accountId, orderId, evId)).toBeNull()
  })
})
