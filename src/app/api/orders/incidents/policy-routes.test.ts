import { beforeEach, describe, expect, it, vi } from 'vitest'

// Route handlers of the criteria screen and of the periodic runner against a fake client: who may call, what reaches the database, with
// which account and actor. RLS, the database guards and the locks are proven by supabase/ci/logistics-policy-detection-*.

const ACC = 'a0000000-0000-4000-8000-000000000001'
const ME = 'b0000000-0000-4000-8000-000000000001'
const ORDER = 'd0000000-0000-4000-8000-000000000001'
const SITE = 'https://crm.example.test'

const h = vi.hoisted(() => ({
  role: 'admin' as string,
  area: 'supervisor' as string | null,
  incidents: true,
  rows: {} as Record<string, unknown>,
  rpc: vi.fn(),
  account: vi.fn(),
  admin: vi.fn(),
}))

/** rpc() answers like supabase-js: awaitable, with abortSignal(). */
const answer = (value: { data: unknown; error: unknown }) => ({
  abortSignal: () => Promise.resolve(value),
  then: (resolve: (v: unknown) => unknown) => resolve(value),
})

function table(name: string) {
  const data = () => ({ data: h.rows[name] ?? [], error: null })
  const b: Record<string, unknown> = {
    select: () => b,
    eq: () => b,
    in: () => b,
    maybeSingle: async () => {
      if (name === 'profiles') return { data: { operational_role: h.area }, error: null }
      if (name === 'logistics_incident_settings') return { data: { enabled: h.incidents, detect_from: '2026-01-01T00:00:00+00:00' }, error: null }
      return { data: null, error: null }
    },
    then: (resolve: (v: unknown) => unknown) => resolve(data()),
  }
  return b
}

vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: () => h.account(),
  toErrorResponse: (e: Error) => new Response(JSON.stringify({ error: e.message }), { status: e.message === 'Unauthorized' ? 401 : 500 }),
}))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => {
    h.admin()
    return { rpc: h.rpc, from: () => ({ select: () => ({ eq: () => ({ maybeSingle: async () => ({ data: { logistics_mvp_enabled: true }, error: null }) }) }) }) }
  },
}))

import { POST as SIMULATE_ENGINE } from './engine-rules/[code]/simulate/route'
import { PUT } from './policy-rules/[code]/route'
import { POST as SIMULATE } from './policy-rules/[code]/simulate/route'
import { GET as LIST } from './policy-rules/route'
import { GET as TICK } from './policy-runner/route'
import { runPolicyRunner } from '@/lib/orders/incidents/policy-runner'

const request = (method: string, body: unknown, headers: Record<string, string> = {}) =>
  new Request(`${SITE}/x`, { method, headers: { origin: SITE, 'content-type': 'application/json', ...headers }, body: JSON.stringify(body) })
const at = (code: string) => ({ params: Promise.resolve({ code }) })
let user = 0

beforeEach(() => {
  vi.unstubAllEnvs()
  vi.stubEnv('NEXT_PUBLIC_SITE_URL', SITE)
  h.role = 'admin'
  h.area = 'supervisor'
  h.incidents = true
  h.rows = {}
  h.rpc.mockReset()
  h.admin.mockReset()
  // a new user per test, so the in-memory rate limiter never carries over
  const userId = `${ME.slice(0, -2)}${String(++user).padStart(2, '0')}`
  h.account.mockImplementation(async () => ({ userId, accountId: ACC, role: h.role, supabase: { from: table } }))
})

describe('who may see and change the criteria', () => {
  it.each([
    ['an agent', () => (h.role = 'agent'), 'admin_required'],
    ['a viewer', () => (h.role = 'viewer'), 'operational_role_required'],
    ['a commercial admin', () => (h.area = 'commercial'), 'operational_role_required'],
    ['an account with audit off', () => (h.incidents = false), 'feature_disabled'],
  ])('refuses %s on every route', async (_name, arrange, error) => {
    arrange()
    for (const response of [await LIST(), await PUT(request('PUT', { enabled: false }), at('AUD-05')), await SIMULATE(request('POST', { threshold_hours: 1 }), at('AUD-05'))]) {
      expect(response.status).toBe(403)
      expect(await response.json()).toEqual({ error })
    }
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it('refuses another origin before reading the session', async () => {
    const response = await PUT(request('PUT', { enabled: false }, { origin: 'https://other.example.test' }), at('AUD-05'))
    expect(response.status).toBe(403)
    expect(h.account).not.toHaveBeenCalled()
  })

  it('lists the six rules as pending and the runner as off when nothing is stored', async () => {
    const body = await (await LIST()).json()
    expect(body.rules.map((r: { code: string; status: string }) => `${r.code}:${r.status}`)).toEqual(
      ['AUD-04', 'AUD-05', 'AUD-06', 'AUD-09', 'AUD-11', 'AUD-13'].map((c) => `${c}:pending`),
    )
    expect(body.rules.every((r: Record<string, unknown>) => r.threshold_hours === null && r.required_from === null && r.signals === null)).toBe(true)
    expect(body.runner).toEqual({ server_enabled: false, account_enabled: false, engine_enabled: false })
    expect(body.engine_rules.map((r: { code: string; enabled: boolean }) => `${r.code}:${r.enabled}`)).toEqual(
      ['AUD-01', 'AUD-03', 'AUD-07', 'AUD-08', 'AUD-14'].map((c) => `${c}:false`),
    )
  })
})

describe('saving', () => {
  it('takes account and actor from the session and passes only this rule’s criterion', async () => {
    h.rpc.mockReturnValue(answer({ data: { ok: true, updated_at: '2026-12-08T00:00:00.000001+00:00' }, error: null }))
    const response = await PUT(request('PUT', { enabled: true, threshold_hours: 12, approved_by_name: 'X', approval_reference: 'REF', expected_updated_at: null }), at('AUD-05'))
    expect(response.status).toBe(200)
    expect(h.rpc).toHaveBeenCalledWith('set_logistics_policy_rule', expect.objectContaining({ p_account: ACC, p_type: 'AUD-05', p_enabled: true, p_hours: 12, p_required: null, p_signals: null }))
  })

  it.each([
    ['AUD-05', { enabled: false, threshold_hours: 0 }, 422],
    ['AUD-05', { enabled: false, threshold_hours: 1.5 }, 422],
    ['AUD-05', { enabled: false, signals: ['shared_guide'] }, 422],
    ['AUD-04', { enabled: false, required_from: { dni: 'confirmed' } }, 422],
    ['AUD-04', { enabled: false, required_from: { phone: 'packing' } }, 422],
    ['AUD-13', { enabled: false, signals: ['same_file'] }, 422],
    ['AUD-05', { enabled: 'yes', threshold_hours: 1 }, 400],
    ['AUD-05', { enabled: false, account_id: ACC }, 400],
    ['AUD-05', { enabled: false, expected_updated_at: 'yesterday' }, 400],
    ['AUD-01', { enabled: false }, 404],
  ])('rejects %s %j before the database', async (code, body, status) => {
    expect((await PUT(request('PUT', body), at(code))).status).toBe(status)
    expect(h.rpc).not.toHaveBeenCalled()
  })

  it.each([['stale', 409], ['approval_required', 422], ['forbidden', 403]])('maps the database answer %s to %i', async (reason, status) => {
    h.rpc.mockReturnValue(answer({ data: { ok: false, reason }, error: null }))
    expect((await PUT(request('PUT', { enabled: false, threshold_hours: 3 }), at('AUD-05'))).status).toBe(status)
  })
})

describe('simulating', () => {
  it('only calls the read-only function and adds the customer names the caller may read', async () => {
    h.rows.order_confirmations = [{ id: ORDER, customer_name: 'Cliente' }]
    h.rpc.mockReturnValue(answer({ data: { ok: true, rule: 'AUD-05', would_create: 1, blockers: [], sample: [{ order_id: ORDER, cause_key: '', outcome: 'create' }] }, error: null }))
    const body = await (await SIMULATE(request('POST', { threshold_hours: 3 }), at('AUD-05'))).json()
    expect(body.sample[0].customer_name).toBe('Cliente')
    expect(h.rpc.mock.calls.map((c) => c[0])).toEqual(['simulate_logistics_policy_detection'])
  })

  it('needs a criterion and reports a cancelled query as such', async () => {
    expect((await SIMULATE(request('POST', {}), at('AUD-05'))).status).toBe(422)
    h.rpc.mockReturnValue(answer({ data: null, error: { code: '57014' } }))
    const response = await SIMULATE(request('POST', { threshold_hours: 3 }), at('AUD-05'))
    expect([response.status, (await response.json()).error]).toEqual([503, 'simulation_timeout'])
  })
})

describe('simulating a detector of the engine', () => {
  const none = { ok: true, rule: 'AUD-07', would_create: 0, would_reopen: 0, would_link: 0, would_clear: 0, already_tracked: 0, not_due: 0, before_detect_from: 0, blockers: [], sample: [] }

  it('calls only the read-only function, with the account of the session', async () => {
    h.rpc.mockImplementation(() => answer({ data: none, error: null }))
    const response = await SIMULATE_ENGINE(request('POST', { p_account: 'otra' }), at('AUD-07'))
    expect(response.status).toBe(200)
    expect(h.rpc.mock.calls).toEqual([['simulate_logistics_engine_detection', expect.objectContaining({ p_account: ACC, p_type: 'AUD-07' })]])
  })

  it('refuses a rule that has its own criterion, an agent and another origin', async () => {
    expect((await SIMULATE_ENGINE(request('POST', {}), at('AUD-05'))).status).toBe(404)
    expect((await SIMULATE_ENGINE(request('POST', {}, { origin: 'https://evil.example' }), at('AUD-07'))).status).toBe(403)
    h.role = 'agent'
    expect((await SIMULATE_ENGINE(request('POST', {}), at('AUD-07'))).status).toBe(403)
    expect(h.rpc).not.toHaveBeenCalled()
  })
})

describe('periodic runner', () => {
  const tick = (secret?: string) => TICK(new Request(`${SITE}/x`, { headers: secret ? { 'x-cron-secret': secret } : {} }))

  it('needs the cron secret', async () => {
    expect((await tick('s')).status).toBe(503)
    vi.stubEnv('AUTOMATION_CRON_SECRET', 'secret')
    expect((await tick()).status).toBe(401)
    expect((await tick('wrong!')).status).toBe(401)
  })

  it('is off unless the server variable says exactly true, without even opening a client', async () => {
    vi.stubEnv('AUTOMATION_CRON_SECRET', 'secret')
    for (const value of [undefined, '', '1', 'TRUE']) {
      if (value !== undefined) vi.stubEnv('LOGISTICS_POLICY_RUNNER_ENABLED', value)
      expect(await (await tick('secret')).json()).toEqual({ enabled: false })
    }
    expect(h.admin).not.toHaveBeenCalled()
  })

  const pairs = [1, 2, 3].map((n) => ({ account_id: `acc-${n}`, type_code: 'AUD-05' }))

  it('keeps going when one account fails and counts what happened', async () => {
    h.rpc.mockImplementation((name: string, args: { p_account: string }) => {
      if (name === 'logistics_policy_due_runs') return answer({ data: pairs, error: null })
      if (args.p_account === 'acc-1') return answer({ data: null, error: { code: '57014' } })
      if (args.p_account === 'acc-2') return answer({ data: { ok: false, reason: 'already_running' }, error: null })
      return answer({ data: { ok: true, created: 2, reopened: 0, linked: 1, cleared: 0 }, error: null })
    })
    const summary = await runPolicyRunner({ rpc: h.rpc } as never)
    expect(summary).toEqual({ due: 3, ran: 1, skipped: 1, failed: 1, deferred: 0, created: 2, reopened: 0, linked: 1, cleared: 0 })
  })

  it('stops starting runs when the time budget is spent', async () => {
    let now = 0
    h.rpc.mockImplementation((name: string) => {
      if (name === 'logistics_policy_due_runs') return answer({ data: pairs, error: null })
      now += 30
      return answer({ data: { ok: true }, error: null })
    })
    const summary = await runPolicyRunner({ rpc: h.rpc } as never, { budgetMs: 40, clock: () => now })
    expect([summary.ran, summary.deferred]).toEqual([2, 1])
  })
})
