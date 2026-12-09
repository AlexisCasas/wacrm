import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it, vi } from 'vitest'

import type { AccountContext } from '@/lib/auth/account'

import { executeLateCancellation, openCancellationReturn } from './execution-service'

const REQUEST = '11111111-1111-4111-8111-111111111111'
const body = { reason: 'aprobada', expected_version: 1, request_key: 'execute-key-0001' }
const ctxWith = (row: unknown) => ({
  accountId: 'acc', userId: 'user',
  supabase: { from: () => ({ select: () => ({ eq: () => ({ eq: () => ({ maybeSingle: async () => ({ data: row, error: null }) }) }) }) }) },
}) as unknown as AccountContext

describe('F3-03B execution service', () => {
  it('never reaches the database for a request the caller cannot see or a malformed body', async () => {
    const rpc = vi.fn()
    expect(await executeLateCancellation(ctxWith(null), { rpc } as never, REQUEST, body)).toMatchObject({ ok: false, status: 404 })
    expect(await executeLateCancellation(ctxWith({ order_id: 'o' }), { rpc } as never, REQUEST, { ...body, account: 'x' })).toMatchObject({ ok: false, status: 400 })
    expect(await executeLateCancellation(ctxWith({ order_id: 'o' }), { rpc } as never, REQUEST, { ...body, expected_version: 0 })).toMatchObject({ ok: false, status: 400 })
    expect(rpc).not.toHaveBeenCalled()
  })

  it('takes account and actor from the session and reports the switch that is off', async () => {
    const rpc = vi.fn(async () => ({ data: null, error: { code: '42501', message: 'feature_disabled' } }))
    expect(await executeLateCancellation(ctxWith({ order_id: 'o' }), { rpc } as never, REQUEST, body)).toMatchObject({ ok: false, status: 403 })
    expect(rpc).toHaveBeenCalledWith('execute_late_cancellation', expect.objectContaining({ p_account: 'acc', p_actor: 'user', p_ack_paid: false }))
  })

  it('opens the return of the order of the request, not of one named by the browser', async () => {
    const rpc = vi.fn(async () => ({ data: { ok: true, case_id: 'c', created: true }, error: null }))
    expect(await openCancellationReturn(ctxWith({ order_id: 'order-1' }), { rpc } as never, REQUEST, { reason: 'x', order_id: 'other' })).toMatchObject({ ok: false, status: 400 })
    expect(await openCancellationReturn(ctxWith({ order_id: 'order-1' }), { rpc } as never, REQUEST, { reason: 'x' })).toMatchObject({ ok: true, status: 201 })
    expect(rpc).toHaveBeenCalledWith('open_cancellation_return_case', expect.objectContaining({ p_order: 'order-1' }))
  })

  it('nothing in the application or the scripts can switch execution on', () => {
    const files = (dir: string): string[] => readdirSync(dir).flatMap((n) => {
      const path = join(dir, n)
      return statSync(path).isDirectory() ? files(path) : [path]
    })
    const writers = [...files('src'), ...files('scripts')]
      .filter((f) => /\.(ts|tsx|mjs|cjs|js|sh)$/.test(f) && !/\.(test|spec)\./.test(f))
      .filter((f) => /execution_enabled\s*[:=]|late_cancellation_approvers/.test(readFileSync(f, 'utf8').replace(/^[ \t]*\/\/.*$/gm, '')))
    expect(writers).toEqual([])
  })
})
