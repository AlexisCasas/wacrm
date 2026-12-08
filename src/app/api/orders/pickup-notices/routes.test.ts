// Fase 3 · F3-02B: cross-origin refusal of the state-changing routes and the runner's two locks. No database, nothing sent.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const admin = vi.fn()
const account = vi.fn()
const run = vi.fn()
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => admin() }))
vi.mock('@/lib/auth/account', async (original) => ({ ...(await original<typeof import('@/lib/auth/account')>()), getCurrentAccount: () => account() }))
vi.mock('@/lib/orders/pickup-notices/runner', async (original) => ({ ...(await original<typeof import('@/lib/orders/pickup-notices/runner')>()), runPickupNoticeRunner: () => run() }))

import { POST as ACT } from './[id]/actions/route'
import { POST as PREPARE } from './prepare/route'
import { GET as RUNNER } from './runner/route'
import { POST as SIMULATE } from './simulate/route'

const post = (headers: Record<string, string>) => new Request('https://wacrm.example/api', { method: 'POST', headers, body: '{}' })
const params = { params: Promise.resolve({ id: '11111111-1111-4111-8111-111111111111' }) }

beforeEach(() => {
  vi.stubEnv('NEXT_PUBLIC_SITE_URL', 'https://wacrm.example')
  vi.stubEnv('AUTOMATION_CRON_SECRET', 'synthetic-secret')
  admin.mockReset()
  account.mockReset()
  run.mockReset().mockResolvedValue({ accounts: 0 })
})
afterEach(() => vi.unstubAllEnvs())

describe('state-changing routes', () => {
  const routes = [['prepare', (r: Request) => PREPARE(r)], ['simulate', (r: Request) => SIMULATE(r)], ['actions', (r: Request) => ACT(r, params)]] as const

  it.each(routes)('%s refuses another origin and a non-JSON body before authenticating', async (_name, call) => {
    expect((await call(post({ origin: 'https://evil.example', 'content-type': 'application/json' }))).status).toBe(403)
    expect((await call(post({ origin: 'https://wacrm.example', 'content-type': 'text/plain' }))).status).toBe(415)
    expect(account).not.toHaveBeenCalled()
    expect(admin).not.toHaveBeenCalled()
  })
})

describe('runner', () => {
  const get = (secret?: string) => RUNNER(new Request('https://wacrm.example/api', { headers: secret ? { 'x-cron-secret': secret } : {} }))

  it('needs the secret', async () => {
    expect((await get()).status).toBe(401)
    expect((await get('wrong')).status).toBe(401)
  })

  it('does nothing, not even a database client, while the server variable is off', async () => {
    const res = await get('synthetic-secret')
    expect(await res.json()).toEqual({ enabled: false })
    expect(run).not.toHaveBeenCalled()
    expect(admin).not.toHaveBeenCalled()
  })

  it('runs only with the exact value', async () => {
    vi.stubEnv('F3_PICKUP_NOTICES_RUNNER_ENABLED', 'true')
    expect(await (await get('synthetic-secret')).json()).toMatchObject({ enabled: true })
    expect(run).toHaveBeenCalledTimes(1)
  })
})
