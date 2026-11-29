import { PostgrestClient } from '@supabase/postgrest-js'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { GATEWAY_RETRY_DELAYS_MS, retryOn503 } from './transient-retry'

// Runs against the REAL postgrest-js with a stubbed `fetch`, so the two facts the helper relies on are checked and not assumed:
// a gateway 503 surfaces as `{ error, status: 503 }`, and the library does not retry a POST (RPC) by itself.

const gateway503 = () => new Response('upstream connect error or disconnect/reset before headers. reset reason: connection termination', { status: 503 })
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })

function client(...responses: Array<() => Response>) {
  const fetch = vi.fn(async () => (responses.length > 1 ? responses.shift()! : responses[0])())
  return { fetch, db: new PostgrestClient('http://gateway.test/rest/v1', { fetch: fetch as unknown as typeof globalThis.fetch }) }
}

let warn: ReturnType<typeof vi.spyOn>
beforeEach(() => { warn = vi.spyOn(console, 'warn').mockImplementation(() => {}) })
afterEach(() => warn.mockRestore())

describe('retryOn503', () => {
  it('without the helper an RPC answered 503 is sent exactly once', async () => {
    const { db, fetch } = client(gateway503, () => json(true))
    const result = await db.rpc('fn')
    expect(result.status).toBe(503)
    expect(result.error).not.toBeNull()
    expect(fetch).toHaveBeenCalledTimes(1)
  })

  it('retries a 503 and returns the recovered answer', async () => {
    const { db, fetch } = client(gateway503, () => json(true))
    const { result, retries } = await retryOn503('fn', () => db.rpc('fn'))
    expect(result.error).toBeNull()
    expect(result.data).toBe(true)
    expect(retries).toBe(1)
    expect(fetch).toHaveBeenCalledTimes(2)
    expect(warn).toHaveBeenCalledWith('[gateway-retry] 503 retried', { operation: 'fn', retries: 1, recovered: true })
  })

  it('is bounded: a persistent 503 is returned after the last delay', async () => {
    const { db, fetch } = client(gateway503)
    const { result, retries } = await retryOn503('fn', () => db.rpc('fn'))
    expect(result.status).toBe(503)
    expect(retries).toBe(GATEWAY_RETRY_DELAYS_MS.length)
    expect(fetch).toHaveBeenCalledTimes(GATEWAY_RETRY_DELAYS_MS.length + 1)
  })

  it.each([400, 409, 500, 504])('does not retry status %i', async (status) => {
    const { db, fetch } = client(() => json({ code: 'x', message: 'no' }, status))
    const { retries } = await retryOn503('fn', () => db.rpc('fn'))
    expect(retries).toBe(0)
    expect(fetch).toHaveBeenCalledTimes(1)
    expect(warn).not.toHaveBeenCalled()
  })

  it('retries a PATCH, which the library does not retry either', async () => {
    const { db, fetch } = client(gateway503, () => new Response(null, { status: 204 }))
    const { result } = await retryOn503('patch', () => db.from('t').update({ a: 1 }).eq('id', 'x'))
    expect(result.error).toBeNull()
    expect(fetch).toHaveBeenCalledTimes(2)
  })
})
