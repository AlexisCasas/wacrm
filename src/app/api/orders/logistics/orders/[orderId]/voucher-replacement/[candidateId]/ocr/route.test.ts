import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { VoucherOcrError } from '@/lib/orders/logistics/ocr/types'

// Contract of the OPTIONAL OCR suggestion for a pending V2/V3 candidate: it only reads (one candidate row, one setting row, one storage download),
// never writes, never activates, never sends anything, and every answer is a suggestion the worker must review.

const getCurrentAccount = vi.fn()
const resolveAccess = vi.fn()
const extract = vi.fn()
const provider = { name: 'gemini' as string, extract: (...a: unknown[]) => extract(...a) }

const writes: string[] = []
const filters: Record<string, Array<[string, unknown]>> = {}
let settingRow: { shalom_voucher_replacement_enabled: boolean } | null
let candidateRow: { storage_path: string; status: string } | null
let download: { data: Blob | null; error: unknown }
let downloaded: string[]

vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: () => getCurrentAccount(),
  toErrorResponse: (e: Error) => new Response(JSON.stringify({ error: e.message }), { status: e.message === 'Unauthorized' ? 401 : 500 }),
}))
vi.mock('@/lib/orders/confirmed-orders', () => ({ resolveConfirmedOrdersAccess: (c: unknown) => resolveAccess(c) }))
vi.mock('@/lib/orders/logistics/ocr/providers', () => ({ resolveOcrProvider: () => provider }))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    from: (table: string) => {
      const chain: Record<string, unknown> = {}
      const record = (name: string) => () => { writes.push(`${table}.${name}`); return chain }
      for (const name of ['insert', 'update', 'upsert', 'delete']) chain[name] = record(name)
      chain.select = () => chain
      chain.eq = (column: string, value: unknown) => { (filters[table] ??= []).push([column, value]); return chain }
      chain.maybeSingle = async () => ({
        data: table === 'order_logistics_settings' ? settingRow : candidateRow,
        error: null,
      })
      return chain
    },
    rpc: (name: string) => { writes.push(`rpc.${name}`); return Promise.resolve({ data: null, error: null }) },
    storage: {
      from: () => ({
        download: async (path: string) => { downloaded.push(path); return download },
        upload: async () => { writes.push('storage.upload'); return { data: null, error: null } },
        remove: async () => { writes.push('storage.remove'); return { data: null, error: null } },
      }),
    },
  }),
}))

import { __resetRateLimitForTests } from '@/lib/rate-limit'
import { POST } from './route'

const ACCOUNT = '11111111-1111-4111-8111-111111111111'
const OTHER_ACCOUNT = '55555555-5555-4555-8555-555555555555'
const ORDER = '22222222-2222-4222-8222-222222222222'
const CANDIDATE = '33333333-3333-4333-8333-333333333333'
const JPEG = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 4])
const ctx = (role = 'agent', userId = 'user-1') => ({ supabase: {}, userId, accountId: ACCOUNT, role })
const call = (orderId = ORDER, candidateId = CANDIDATE, init: RequestInit = {}) =>
  POST(new Request('http://x/ocr', { method: 'POST', ...init }), { params: Promise.resolve({ orderId, candidateId }) })
const field = (value: string | null, confidence: number) => ({ value, confidence })
const output = (fields: Record<string, { value: string | null; confidence: number }>) => ({ provider: 'gemini', model: 'm', fields })
const GOOD = output({
  shalom_number: field('700123456', 0.97), shalom_code: field('ab12', 0.9), destination: field('AREQUIPA', 0.88), dni: field('12345678', 0.93),
  customer_name: field('Persona Sintetica', 0.9), amount: field('10.00', 0.9),
})

beforeEach(() => {
  vi.stubEnv('WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW', 'true')
  vi.stubEnv('WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED', 'true')
  __resetRateLimitForTests()
  writes.length = 0
  for (const key of Object.keys(filters)) delete filters[key]
  downloaded = []
  provider.name = 'gemini'
  getCurrentAccount.mockResolvedValue(ctx())
  resolveAccess.mockResolvedValue({ kind: 'ok', operationalRole: 'logistics' })
  settingRow = { shalom_voucher_replacement_enabled: true }
  candidateRow = { storage_path: `${ACCOUNT}/${ORDER}/v2.jpg`, status: 'pending_review' }
  download = { data: new Blob([JPEG]), error: null }
  extract.mockReset()
  extract.mockResolvedValue(GOOD)
})
afterEach(() => vi.unstubAllEnvs())

describe('POST …/voucher-replacement/[candidateId]/ocr', () => {
  it('reads number, code, destination and DNI; the code is upper-cased; the answer is not cacheable', async () => {
    const response = await call()
    expect(response.status).toBe(200)
    expect(response.headers.get('cache-control')).toBe('no-store')
    expect(await response.json()).toEqual({ fields: { number: '700123456', code: 'AB12', destination: 'AREQUIPA', dni: '12345678' } })
    // Fields the review screen does not use (name, amount) are never returned.
    expect(JSON.stringify(await (await call()).json())).not.toContain('Persona')
  })

  it('never writes: no insert/update/upsert/delete/rpc, no upload, no activation, nothing persisted', async () => {
    await call()
    await call()
    expect(writes).toEqual([])
    expect(downloaded).toEqual([`${ACCOUNT}/${ORDER}/v2.jpg`, `${ACCOUNT}/${ORDER}/v2.jpg`])
  })

  it('server gates off -> 404 feature_disabled before any session, query or download', async () => {
    vi.stubEnv('WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED', 'false')
    const response = await call()
    expect([response.status, await response.json()]).toEqual([404, { error: 'feature_disabled' }])
    vi.stubEnv('WACRM_SHALOM_VOUCHER_REPLACEMENT_WRITE_ENABLED', 'true')
    vi.stubEnv('WACRM_SHALOM_VOUCHER_REPLACEMENT_PREVIEW', '')
    expect((await call()).status).toBe(404)
    expect(getCurrentAccount).not.toHaveBeenCalled()
    expect(downloaded).toEqual([])
    expect(extract).not.toHaveBeenCalled()
  })

  it('no session -> 401; commercial / no operational area -> 403; viewer -> 403; the provider is never called', async () => {
    getCurrentAccount.mockRejectedValueOnce(new Error('Unauthorized'))
    expect((await call()).status).toBe(401)
    resolveAccess.mockResolvedValueOnce({ kind: 'forbidden' })
    expect((await call()).status).toBe(403)
    resolveAccess.mockResolvedValueOnce({ kind: 'disabled' })
    expect(await (await call()).json()).toEqual({ error: 'feature_disabled' })
    getCurrentAccount.mockResolvedValueOnce(ctx('viewer'))
    expect((await call()).status).toBe(403)
    expect(extract).not.toHaveBeenCalled()
    expect(downloaded).toEqual([])
  })

  it('cross-site requests are refused', async () => {
    const response = await call(ORDER, CANDIDATE, { headers: { 'sec-fetch-site': 'cross-site' } })
    expect(response.status).toBe(403)
    expect(extract).not.toHaveBeenCalled()
  })

  it('malformed ids -> 400 and nothing is read', async () => {
    expect((await call('not-a-uuid')).status).toBe(400)
    expect((await call(ORDER, '../../etc/passwd')).status).toBe(400)
    expect(downloaded).toEqual([])
  })

  it('account isolation: the candidate and the setting are looked up with the SESSION account, never a client value', async () => {
    candidateRow = null // another account\'s candidate does not match the session account filter
    const response = await call(ORDER, CANDIDATE, { headers: { 'x-account-id': OTHER_ACCOUNT } })
    expect([response.status, await response.json()]).toEqual([404, { error: 'not_found' }])
    expect(filters.order_voucher_replacement_candidates).toEqual(expect.arrayContaining([['account_id', ACCOUNT], ['order_id', ORDER], ['id', CANDIDATE]]))
    expect(filters.order_logistics_settings).toEqual([['account_id', ACCOUNT]])
    expect(JSON.stringify(filters)).not.toContain(OTHER_ACCOUNT)
    expect(downloaded).toEqual([])
    expect(extract).not.toHaveBeenCalled()
  })

  it('account switch off -> 403 feature_disabled; missing setting row counts as off', async () => {
    settingRow = { shalom_voucher_replacement_enabled: false }
    expect([(await call()).status]).toEqual([403])
    settingRow = null
    expect((await call()).status).toBe(403)
    expect(extract).not.toHaveBeenCalled()
  })

  it('only a pending candidate can be read: activated, rejected or superseded -> 409', async () => {
    for (const status of ['activated', 'rejected', 'superseded', 'validated']) {
      candidateRow = { storage_path: 'x/y.jpg', status }
      const response = await call()
      expect([status, response.status, (await response.json()).error]).toEqual([status, 409, 'candidate_closed'])
    }
    expect(downloaded).toEqual([])
  })

  it('provider not configured -> 503 ocr_not_configured (manual capture keeps working)', async () => {
    provider.name = 'not_configured'
    const response = await call()
    expect([response.status, await response.json()]).toEqual([503, { error: 'ocr_not_configured' }])
    expect(downloaded).toEqual([])
  })

  it('stored file missing, empty, not an allowed type or too large -> typed error, provider not called', async () => {
    download = { data: null, error: { message: 'secret storage detail' } }
    const missing = await call()
    expect([missing.status, await missing.json()]).toEqual([502, { error: 'ocr_file_unavailable' }])
    download = { data: new Blob([]), error: null }
    expect((await call()).status).toBe(422)
    download = { data: new Blob([new Uint8Array([1, 2, 3, 4, 5])]), error: null }
    expect((await call()).status).toBe(422)
    download = { data: new Blob([new Uint8Array(8 * 1024 * 1024 + 1).fill(0xff)]), error: null }
    expect((await call()).status).toBe(422)
    expect(extract).not.toHaveBeenCalled()
  })

  it.each([
    ['ocr_provider_error', 502],
    ['ocr_rate_limited', 502],
    ['ocr_unreadable', 502],
    ['ocr_invalid_response', 502],
    ['ocr_timeout', 504],
  ] as const)('provider error %s -> HTTP %i with the typed code only (no provider text, no voucher content)', async (code, status) => {
    extract.mockRejectedValueOnce(new VoucherOcrError(code))
    const response = await call()
    expect([response.status, await response.json()]).toEqual([status, { error: code }])
  })

  it('an unexpected provider failure becomes ocr_provider_error and leaks nothing', async () => {
    extract.mockRejectedValueOnce(new Error('API key AIza-SECRET rejected for model xyz'))
    const response = await call()
    const text = await response.text()
    expect([response.status, JSON.parse(text)]).toEqual([502, { error: 'ocr_provider_error' }])
    expect(text).not.toContain('AIza')
  })

  it('a provider that never answers is cut at the OCR timeout (504) and its request is aborted', async () => {
    vi.useFakeTimers()
    try {
      let signal: AbortSignal | undefined
      extract.mockImplementationOnce((input: { signal?: AbortSignal }) => { signal = input.signal; return new Promise(() => undefined) })
      const pending = call()
      await vi.advanceTimersByTimeAsync(30_000)
      const response = await pending
      expect([response.status, await response.json()]).toEqual([504, { error: 'ocr_timeout' }])
      expect(signal?.aborted).toBe(true)
    } finally {
      vi.useRealTimers()
    }
  })

  it('low confidence, malformed and missing fields come back EMPTY so the worker types them (never guessed, never half-filled)', async () => {
    extract.mockResolvedValueOnce(output({
      shalom_number: field('700123456', 0.74), // below 0.75
      shalom_code: field('AB 12!', 0.99), // not alphanumeric
      destination: field(null, 0), // unreadable
      dni: field('1234', 0.99), // too short
    }))
    expect(await (await call()).json()).toEqual({ fields: { number: '', code: '', destination: '', dni: '' } })

    extract.mockResolvedValueOnce(output({ dni: field('12345678', 0.8), shalom_number: field('7001', 0.9), shalom_code: field('ZZ', 0.9) }))
    expect(await (await call()).json()).toEqual({ fields: { number: '', code: '', destination: '', dni: '12345678' } })
  })

  it('a doubtful field (confidence capped by the provider) is not suggested', async () => {
    extract.mockResolvedValueOnce(output({ ...GOOD.fields, dni: field('12345678', 0.5), destination: field('AREQUIPA', 0.5) }))
    const body = await (await call()).json()
    expect(body.fields.dni).toBe('')
    expect(body.fields.destination).toBe('')
    expect(body.fields.number).toBe('700123456')
  })

  it('hostile provider output is reduced to the four plain strings', async () => {
    extract.mockResolvedValueOnce(output({
      shalom_number: field('700123456; DROP TABLE order_documents', 0.99),
      shalom_code: field('<script>', 0.99),
      destination: field('x'.repeat(400), 0.99),
      dni: field('12345678', 0.99),
      extra: field('ignored', 1),
    }))
    const body = await (await call()).json()
    expect(Object.keys(body)).toEqual(['fields'])
    expect(Object.keys(body.fields).sort()).toEqual(['code', 'destination', 'dni', 'number'])
    expect(body.fields.number).toBe('')
    expect(body.fields.code).toBe('')
    expect(body.fields.destination.length).toBeLessThanOrEqual(150)
    expect(body.fields.dni).toBe('12345678')
  })

  it('rate limit: 10 reads per minute per user and account; the 11th is 429; another user is not affected', async () => {
    for (let i = 0; i < 10; i += 1) expect((await call()).status).toBe(200)
    expect((await call()).status).toBe(429)
    getCurrentAccount.mockResolvedValue(ctx('agent', 'user-2'))
    expect((await call()).status).toBe(200)
  })
})
