import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

// CALL-ROUTE-01: the real route and the real operator guard over a synthetic
// database. The stored route itself is decided in SQL
// (supabase/ci/whatsapp-call-routing-test.sql). No Meta, no real calls.
const BUSINESS = '740434745820831'
const h = vi.hoisted(() => ({
  actor: { accountId: 'account-a', userId: 'user-1', role: 'agent' },
  profiles: [] as Array<Record<string, unknown>>,
  sessions: [] as Array<Record<string, unknown>>,
  rpc: [] as string[],
}))

vi.mock('@/lib/auth/account', () => {
  class ForbiddenError extends Error { status = 403 }
  return {
    ForbiddenError,
    requireRole: vi.fn(async () => h.actor),
    toErrorResponse: (error: { status?: number }) => Response.json({}, { status: error.status ?? 500 }),
  }
})

vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    from: (table: string) => {
      let rows: Array<Record<string, unknown>> = table === 'profiles' ? h.profiles
        : table === 'whatsapp_call_sessions' ? h.sessions
          : table === 'whatsapp_config'
            ? [{ account_id: h.actor.accountId, phone_number_id: '740434745820831', status: 'connected', access_token: 'x' }]
            : []
      const q = {
        select: () => q,
        eq: (key: string, value: unknown) => { rows = rows.filter((row) => row[key] === value); return q },
        in: (key: string, values: unknown[]) => { rows = rows.filter((row) => values.includes(row[key])); return q },
        order: () => q,
        limit: async () => ({ data: rows, error: null }),
        maybeSingle: async () => ({ data: rows[0] ?? null, error: null }),
      }
      return q
    },
    rpc: async (name: string) => {
      h.rpc.push(name)
      return { data: true, error: null }
    },
  }),
}))

vi.mock('@/lib/rate-limit', () => ({
  checkRateLimit: () => ({ success: true }),
  rateLimitResponse: () => Response.json({}, { status: 429 }),
  RATE_LIMITS: { send: {} },
}))

import { GET, POST } from './route'

const env = { ...process.env }

function session(name: string, route: string | null, overrides: Record<string, unknown> = {}) {
  return {
    account_id: 'account-a', phone_number_id: BUSINESS, call_id: `wacid.${name}`,
    direction: 'USER_INITIATED', state: 'offered', inbound_route: route,
    conversation_id: name, customer_name: name, customer_phone: '51911122233',
    session_sdp_expires_at: new Date(Date.now() + 45_000).toISOString(),
    claimed_by_user_id: null, accepted_by_user_id: null, initiated_by_user_id: null,
    terminal_status: null, signal_status: null, rejected_by_user_id: null, ended_by_user_id: null,
    ...overrides,
  }
}

function as(area: string | null, accountId = 'account-a') {
  h.actor = { accountId, userId: 'user-1', role: 'agent' }
  h.profiles = [{ account_id: accountId, user_id: 'user-1', account_role: 'agent', operational_role: area }]
}

const get = (query = '') => GET(new Request(`https://wacrm.test/api/whatsapp/calls${query}`))
const post = (action: string, callId: string) => POST(new Request('https://wacrm.test/api/whatsapp/calls', {
  method: 'POST',
  headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify({ action, call_id: callId }),
}))
const alerted = async () => ((await (await get('?inbox_alerts=1')).json()).calls as Array<{ conversation_id: string }>)
  .map((call) => call.conversation_id).sort()

beforeEach(() => {
  process.env.WHATSAPP_CALLING_ENABLED = 'true'
  process.env.WHATSAPP_CALLING_PILOT_PHONE_NUMBER_IDS = BUSINESS
  process.env.WHATSAPP_CALLING_KEYLER_ALL_CONTACTS = 'true'
  h.rpc = []
  h.sessions = [
    session('com', 'commercial'),
    session('log', 'logistics'),
    session('unrouted', null),
    session('out', null, { direction: 'BUSINESS_INITIATED', state: 'connecting' }),
    session('foreign', 'commercial', { account_id: 'account-b' }),
  ]
})

afterEach(() => { process.env = { ...env } })

describe('CALL-ROUTE-01 recipients', () => {
  it.each([
    ['commercial', ['com']],
    ['logistics', ['log', 'unrouted']],
    ['supervisor', ['com', 'log', 'unrouted']],
  ])('rings only the routed calls of its account for %s', async (area, expected) => {
    as(area)
    expect(await alerted()).toEqual(expected)
  })

  it.each([
    ['commercial', ['wacid.com']],
    ['logistics', ['wacid.log', 'wacid.unrouted']],
    ['supervisor', ['wacid.com', 'wacid.log', 'wacid.unrouted']],
  ])('offers claim to %s only on its own calls', async (area, expected) => {
    as(area)
    const { calls } = await (await get()).json()
    expect(calls.filter((call: { claim_available: boolean }) => call.claim_available)
      .map((call: { call_id: string }) => call.call_id).sort()).toEqual(expected)
  })

  it('lists and opens nothing but Commercial incoming calls for Commercial', async () => {
    as('commercial')
    const { calls } = await (await get()).json()
    expect(calls.map((call: { call_id: string }) => call.call_id)).toEqual(['wacid.com'])
    expect((await get('?call_id=wacid.com')).status).toBe(200)
    for (const id of ['log', 'unrouted', 'out', 'foreign']) {
      expect((await get(`?call_id=wacid.${id}`)).status).toBe(404)
    }
  })

  it.each([
    ['commercial', 'com', 200], ['commercial', 'log', 403], ['commercial', 'unrouted', 403],
    ['commercial', 'out', 403], ['commercial', 'foreign', 403],
    ['logistics', 'com', 403], ['logistics', 'log', 200], ['logistics', 'unrouted', 200],
    ['supervisor', 'com', 200], ['supervisor', 'log', 200],
    [null, 'com', 403], [null, 'log', 403],
  ])('claim by %s on %s → %i', async (area, id, status) => {
    as(area)
    expect((await post('claim', `wacid.${id}`)).status).toBe(status)
    expect(h.rpc.includes('whatsapp_call_claim')).toBe(status === 200)
  })

  it.each(['accept', 'pre_accept', 'reject', 'terminate'])('blocks %s by the other profile', async (action) => {
    as('logistics')
    expect((await post(action, 'wacid.com')).status).toBe(403)
    as('commercial')
    expect((await post(action, 'wacid.log')).status).toBe(403)
    expect(h.rpc).toEqual([])
  })

  it.each(['connect', 'check_permission', 'request_permission'])('keeps %s away from Commercial', async (action) => {
    as('commercial')
    expect((await post(action, 'wacid.com')).status).toBe(403)
    expect(h.rpc).toEqual([])
  })

  it('gives another account none of these calls', async () => {
    as('supervisor', 'account-b')
    expect(await alerted()).toEqual(['foreign'])
    expect((await get('?call_id=wacid.com')).status).toBe(404)
  })
})
