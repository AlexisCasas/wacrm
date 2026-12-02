import type { SupabaseClient } from '@supabase/supabase-js'
import { describe, expect, it } from 'vitest'

import { transitionDraft } from '@/lib/orders/logistics/drafts'
import { uploadVoucher } from '@/lib/orders/logistics/documents'

const ACCOUNT = '11111111-1111-4111-8111-111111111111'
const USER = '99999999-9999-4999-8999-999999999999'
const ORDER = '22222222-2222-4222-8222-222222222222'
const DOC = '33333333-3333-4333-8333-333333333333'
const PATH = `account-${ACCOUNT}/orders/${ORDER}/vouchers/${DOC}/v.pdf`
const PDF = new TextEncoder().encode('%PDF-1.7\nvoucher bytes')
const ctx = { userId: USER, accountId: ACCOUNT }

function fake(opts: { rpc?: { data?: unknown; error?: { code: string; message: string } }; view?: Record<string, unknown> | null } = {}) {
  const calls = { rpcs: [] as Array<{ name: string; args: Record<string, unknown> }>, removes: [] as string[][], uploads: [] as string[] }
  const view = opts.view === undefined ? { id: DOC, status: 'pending_review', row_version: 2 } : opts.view
  const admin = {
    storage: {
      from: () => ({
        upload: async (path: string) => (calls.uploads.push(path), { error: null }),
        remove: async (paths: string[]) => (calls.removes.push(paths), { error: null }),
      }),
    },
    rpc: async (name: string, args: Record<string, unknown>) => (calls.rpcs.push({ name, args }), { data: opts.rpc?.data ?? null, error: opts.rpc?.error ?? null }),
    from: () => {
      const b: Record<string, unknown> = {
        select: (cols: string) => ((b._cols = cols), b),
        eq: () => b,
        maybeSingle: async () => ({ data: String(b._cols) === 'storage_path' ? { storage_path: PATH } : String(b._cols).includes('content_hash') ? null : view, error: null }),
      }
      return b
    },
  } as unknown as SupabaseClient
  return { admin, calls }
}

describe('transitionDraft · validation (nothing reaches the database)', () => {
  it.each([
    ['bad document id', 'nope', { action: 'submit' }, 'invalid_document_id'],
    ['unknown action', DOC, { action: 'validate' }, 'invalid_action'],
    ['missing action', DOC, {}, 'invalid_action'],
    ['bad row version', DOC, { action: 'submit', expectedRowVersion: 0 }, 'invalid_row_version'],
    ['row version as text', DOC, { action: 'discard', expectedRowVersion: '1' }, 'invalid_row_version'],
  ])('%s', async (_n, id, input, error) => {
    const f = fake()
    expect(await transitionDraft(ctx, f.admin, id, input)).toMatchObject({ ok: false, status: 400, error })
    expect(f.calls.rpcs).toHaveLength(0)
  })
})

describe('transitionDraft · submit', () => {
  it('calls ONLY the draft RPC with the account and actor of the SESSION, never the review RPC, and returns the document', async () => {
    const f = fake({ rpc: { data: { ok: true, changed: true, status: 'pending_review', row_version: 2 } } })
    const r = await transitionDraft(ctx, f.admin, DOC, { action: 'submit', expectedRowVersion: 1 })
    expect(r).toMatchObject({ ok: true, status: 200, body: { changed: true, status: 'pending_review', document: { id: DOC } } })
    expect(f.calls.rpcs).toEqual([{ name: 'submit_order_voucher_draft', args: { p_account: ACCOUNT, p_actor: USER, p_doc: DOC, p_expected_row_version: 1 } }])
    expect(f.calls.removes).toHaveLength(0)
  })

  it('a second submit is an idempotent replay: ok, unchanged', async () => {
    const f = fake({ rpc: { data: { ok: true, changed: false, status: 'pending_review' } } })
    expect(await transitionDraft(ctx, f.admin, DOC, { action: 'submit' })).toMatchObject({ ok: true, body: { changed: false } })
  })

  it.each([
    ['not_draft', 409],
    ['stale', 409],
    ['order_locked', 409],
    ['order_cancelled', 409],
    ['not_a_voucher', 400],
  ])('the database refuses with %s -> %s and nothing else happens', async (reason, status) => {
    const f = fake({ rpc: { data: { ok: false, reason } } })
    expect(await transitionDraft(ctx, f.admin, DOC, { action: 'submit' })).toMatchObject({ ok: false, status, error: reason })
    expect(f.calls.removes).toHaveLength(0)
  })
})

describe('transitionDraft · discard', () => {
  it('is a LOGICAL deletion: the database is called, Storage is NEVER touched and no path is returned', async () => {
    const f = fake({ rpc: { data: { ok: true, changed: true, status: 'discarded' } } })
    const r = await transitionDraft(ctx, f.admin, DOC, { action: 'discard', expectedRowVersion: 1 })
    expect(r).toMatchObject({ ok: true, body: { changed: true, status: 'discarded', document: null } })
    expect(f.calls.rpcs).toEqual([{ name: 'discard_order_voucher_draft', args: { p_account: ACCOUNT, p_actor: USER, p_doc: DOC, p_expected_row_version: 1 } }])
    expect(f.calls.removes).toHaveLength(0)
    expect(JSON.stringify(r)).not.toContain('account-')
  })

  it('a replay (already discarded) is ok and unchanged', async () => {
    const f = fake({ rpc: { data: { ok: true, changed: false, status: 'discarded' } } })
    expect(await transitionDraft(ctx, f.admin, DOC, { action: 'discard' })).toMatchObject({ ok: true, body: { changed: false } })
    expect(f.calls.removes).toHaveLength(0)
  })

  it.each(['not_draft', 'stale', 'order_locked'])('a refusal (%s) is a 409: a voucher in review / validated can never be deleted here', async (reason) => {
    const f = fake({ rpc: { data: { ok: false, reason, status: 'validated' } } })
    expect(await transitionDraft(ctx, f.admin, DOC, { action: 'discard' })).toMatchObject({ ok: false, status: 409, error: reason })
  })

  it('a cross-account / unknown id (database 42501) is a plain 404', async () => {
    const f = fake({ rpc: { error: { code: '42501', message: 'forbidden' } } })
    expect(await transitionDraft(ctx, f.admin, DOC, { action: 'discard' })).toMatchObject({ ok: false, status: 404, error: 'not_found' })
  })

  it('feature disabled or no permission in the database (42501 feature_disabled) is a 403', async () => {
    const f = fake({ rpc: { error: { code: '42501', message: 'feature_disabled' } } })
    expect(await transitionDraft(ctx, f.admin, DOC, { action: 'submit' })).toMatchObject({ ok: false, status: 403, error: 'feature_disabled' })
  })
})

describe('uploadVoucher · as a draft', () => {
  const input = (over: Record<string, unknown> = {}) => ({ fileName: 'v.pdf', bytes: PDF, orderId: ORDER as string | null, batchId: null as string | null, requestKey: 'req-d1', allowDuplicate: false, asDraft: true, ...over })

  it('a draft needs a known order and is never part of a bulk batch (nothing uploaded)', async () => {
    for (const over of [{ orderId: null }, { batchId: '44444444-4444-4444-8444-444444444444' }]) {
      const f = fake()
      expect(await uploadVoucher(ctx, f.admin, input(over), () => DOC)).toMatchObject({ ok: false, status: 400, error: 'draft_requires_order' })
      expect(f.calls.uploads).toHaveLength(0)
      expect(f.calls.rpcs).toHaveLength(0)
    }
  })

  it('saves through save_order_voucher_draft (not register_order_document) and answers 201', async () => {
    const f = fake({ rpc: { data: { ok: true, created: true, document_id: DOC } }, view: { id: DOC, status: 'draft', row_version: 1 } })
    const r = await uploadVoucher(ctx, f.admin, input(), () => DOC)
    expect(r).toMatchObject({ ok: true, status: 201, body: { created: true, document: { id: DOC, status: 'draft' } } })
    expect(f.calls.rpcs.map((c) => c.name)).toEqual(['save_order_voucher_draft'])
    expect(f.calls.rpcs[0].args).toMatchObject({ p_account: ACCOUNT, p_actor: USER, p_order: ORDER })
    expect(f.calls.rpcs[0].args).not.toHaveProperty('p_batch')
  })

  it('a cancelled order or a packaging lock removes the orphan object and returns 409', async () => {
    for (const reason of ['order_cancelled', 'order_locked']) {
      const f = fake({ rpc: { data: { ok: false, reason } } })
      expect(await uploadVoucher(ctx, f.admin, input(), () => DOC)).toMatchObject({ ok: false, status: 409, error: reason })
      expect(f.calls.removes).toHaveLength(1)
    }
  })
})
