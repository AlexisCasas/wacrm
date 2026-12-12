import { readdirSync, readFileSync } from 'node:fs'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

// SHALOM-P05 specific corrective: the order sender's logistics notice has its OWN BSUID authorization (bsuid_logistics_send_check), independent of
// agents and Flows. Every other origin stays refused. Nothing leaves the process: the database is in memory and the verdict is a stub.
const h = vi.hoisted(() => ({ db: null as unknown as import('@/test/in-memory-db').InMemoryDb }))
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => h.db.client }))

import { createInMemoryDb } from '@/test/in-memory-db'
import { resetBsuidScopeCache } from './bsuid-flow-auth'
import { BsuidSendBlockedError, resolveContactTarget } from './recipient'

const ACC = 'aaaaaaaa-0000-4000-8000-00000000000a'
const BSUID = 'PE.QA0000000000001'
const PN = '1000000000000001'
const WABA = '3000000000000001'
const PILOT = 'WHATSAPP_BSUID_PILOT'
const TOKEN = 'cccccccc-0000-4000-8000-00000000000c'
const NOW = '2026-12-12T10:00:00.000Z'
const ctx = { messageId: 'msg-1', templateName: 'pedido_llegada_destino', templateLanguage: 'es', conversationId: 'conv-1', claimToken: TOKEN, now: NOW }

let verdict: unknown
let verdictError: boolean
let verdictArgs: Record<string, unknown>[]

function world(opts: { pilot?: boolean; phone?: string } = {}) {
  h.db = createInMemoryDb({ whatsapp_config: [{ id: 'cfg', account_id: ACC, user_id: 'owner', phone_number_id: PN, waba_id: WABA, access_token: 'enc', status: 'connected' }] })
  if (opts.pilot !== false) process.env[PILOT] = `${ACC}:${PN}:${WABA}`; else delete process.env[PILOT]
  h.db.tables.contacts.push({ id: 'contact-1', account_id: ACC, user_id: 'owner', phone: opts.phone ?? '', phone_optional: !opts.phone, name: 'Ana', blocked: false })
  h.db.tables.contact_identities.push({ id: 'i1', account_id: ACC, contact_id: 'contact-1', kind: 'bsuid', value: BSUID, superseded_at: null, send_authorized_remaining: 0 })
  const client = h.db.client as unknown as { rpc: (n: string, a: Record<string, unknown>) => Promise<unknown> }
  const real = client.rpc.bind(client)
  client.rpc = async (name: string, args: Record<string, unknown>) => {
    if (name === 'bsuid_logistics_send_check') {
      verdictArgs.push(args)
      return verdictError ? { data: null, error: { code: 'XX000', message: 'simulated' } } : { data: verdict, error: null }
    }
    return real(name, args)
  }
}
const resolve = (opts: Parameters<typeof resolveContactTarget>[3]) => resolveContactTarget(h.db.client as never, ACC, { id: 'contact-1', phone: '' }, opts)
const blocked = () => h.db.tables.contact_identity_audit.filter((a) => a.event === 'send_blocked')

beforeEach(() => {
  verdict = 'ok'; verdictError = false; verdictArgs = []
  resetBsuidScopeCache()
  vi.spyOn(console, 'warn').mockImplementation(() => {})
})
afterEach(() => { delete process.env[PILOT]; vi.restoreAllMocks() })

describe('logistics_notice origin', () => {
  it('an authorized notice resolves to the BSUID and asks the database about exactly that ledger row', async () => {
    world()
    expect(await resolve({ origin: 'logistics_notice', logisticsNotice: ctx })).toEqual({ kind: 'bsuid', bsuid: BSUID })
    expect(verdictArgs).toEqual([{ p_account_id: ACC, p_contact_id: 'contact-1', p_message_id: 'msg-1', p_conversation_id: 'conv-1', p_template_name: 'pedido_llegada_destino',
      p_template_language: 'es', p_claim_token: TOKEN, p_bsuid: BSUID, p_now: NOW }])
    expect(blocked()).toHaveLength(0)
  })

  it.each(['not_authorized', 'switch_off', 'not_at_destination', 'order_closed', 'equivalent_notice_exists', 'rate_limited', 'duplicate_risk', 'claim_mismatch', 'lease_expired', 'identity_mismatch', 'identity_changed', 'conversation_changed', 'authorization_binding_mismatch'])('a refusal (%s) blocks the send and is audited with its reason', async (reason) => {
    world(); verdict = reason
    await expect(resolve({ origin: 'logistics_notice', logisticsNotice: ctx })).rejects.toMatchObject({ code: 'bsuid_logistics_not_authorized' })
    expect(blocked()).toHaveLength(1)
    expect(blocked()[0].detail).toEqual({ code: 'bsuid_logistics_not_authorized', reason })
  })

  it('an unexpected verdict (null, non-string, anything but ok) fails closed', async () => {
    for (const v of [null, true, 'OK', 'ok ', undefined]) {
      world(); verdict = v
      await expect(resolve({ origin: 'logistics_notice', logisticsNotice: ctx })).rejects.toBeInstanceOf(BsuidSendBlockedError)
    }
  })

  it('a database error fails closed as bsuid_check_failed', async () => {
    world(); verdictError = true
    await expect(resolve({ origin: 'logistics_notice', logisticsNotice: ctx })).rejects.toMatchObject({ code: 'bsuid_check_failed' })
  })

  it('without the ledger context it is refused as an ordinary automation, with no database question', async () => {
    world()
    await expect(resolve({ origin: 'logistics_notice' })).rejects.toMatchObject({ code: 'bsuid_automated_blocked' })
    for (const bad of [{ messageId: '' }, { claimToken: '' }, { templateLanguage: '' }]) {
      await expect(resolve({ origin: 'logistics_notice', logisticsNotice: { ...ctx, ...bad } })).rejects.toMatchObject({ code: 'bsuid_automated_blocked' })
    }
    expect(verdictArgs).toHaveLength(0)
  })

  it('the BSUID pilot switch still has the last word: pilot off -> bsuid_disabled, no database question', async () => {
    world({ pilot: false })
    await expect(resolve({ origin: 'logistics_notice', logisticsNotice: ctx })).rejects.toMatchObject({ code: 'bsuid_disabled' })
    expect(verdictArgs).toHaveLength(0)
  })

  it('a contact with a valid phone is addressed by phone exactly as before: no pilot rule, no database question', async () => {
    world({ phone: '51900000001' })
    expect(await resolveContactTarget(h.db.client as never, ACC, { id: 'contact-1', phone: '51900000001' }, { origin: 'logistics_notice', logisticsNotice: ctx })).toEqual({ kind: 'phone', phone: '51900000001' })
    expect(verdictArgs).toHaveLength(0)
  })
})

describe('the other origins stay refused for a BSUID contact', () => {
  it.each([
    ['automated', { origin: 'automated' as const }],
    ['automated with a ledger context', { origin: 'automated' as const, logisticsNotice: ctx }],
    ['flow without a run', { origin: 'flow' as const }],
    ['manual_reply without a person', { origin: 'manual_reply' as const }],
  ])('%s', async (_name, opts) => {
    world()
    await expect(resolve(opts as never)).rejects.toMatchObject({ code: expect.stringMatching(/^bsuid_/) })
    expect(verdictArgs).toHaveLength(0)
  })
})

describe('the order sender', () => {
  const src = readFileSync(new URL('../orders/shalom/customer-message.ts', import.meta.url), 'utf8')
  it('sends the arrival notice as a logistics notice carrying its own ledger row', () => {
    expect(src).toContain("origin: 'logistics_notice'")
    expect(src).toContain('logisticsNotice: { messageId: m.id, templateName: tName, templateLanguage: resolved.language, conversationId: m.conversation_id, claimToken: m.claim_token, now: clock(deps).toISOString() }')
    expect(src).not.toContain("origin: 'automated'")
  })
  it('does not burn automatic attempts on a BSUID block: it waits for a person', () => {
    expect(src).toMatch(/NO_AUTO_RETRY = new Set\(\[[^\]]*'bsuid_send_blocked'/)
  })
})

// The origin and the ledger context can only come from the order sender: no HTTP route, no other module builds them.
describe('no public path can use the logistics origin', () => {
  const root = new URL('../../', import.meta.url)
  const walk = (dir: URL): URL[] => readdirSync(dir, { withFileTypes: true }).flatMap((e) => e.isDirectory() ? (e.name === 'node_modules' ? [] : walk(new URL(`${e.name}/`, dir))) : [new URL(e.name, dir)])
  const files = walk(root).filter((u) => /\.(ts|tsx)$/.test(u.pathname) && !/\.test\.|\.qa\./.test(u.pathname))
  const mentions = (needle: string) => files.filter((u) => readFileSync(u, 'utf8').includes(needle)).map((u) => u.pathname.split('/src/')[1])
  it("'logistics_notice' appears only in the type, the resolver, the send core and the Shalom sender", () => {
    expect(mentions("logistics_notice").sort()).toEqual(['lib/orders/shalom/customer-message.ts', 'lib/whatsapp/recipient.ts', 'lib/whatsapp/send-message.ts'])
  })
  it('the ledger context (logisticsNotice) is built by the sender only; routes never read it from a request', () => {
    expect(mentions('logisticsNotice').sort()).toEqual(['lib/orders/shalom/customer-message.ts', 'lib/whatsapp/recipient.ts', 'lib/whatsapp/send-message.ts'])
    for (const route of ['app/api/whatsapp/send/route.ts', 'app/api/v1/messages/route.ts']) {
      const text = readFileSync(new URL(`../../${route}`, import.meta.url), 'utf8')
      expect(text).not.toMatch(/logistics/i)
    }
  })
  it('the public API route sends with the default origin and the dashboard route with manual_reply', () => {
    expect(readFileSync(new URL('../../app/api/v1/messages/route.ts', import.meta.url), 'utf8')).not.toMatch(/origin\s*:/)
    expect(readFileSync(new URL('../../app/api/whatsapp/send/route.ts', import.meta.url), 'utf8')).toMatch(/origin: 'manual_reply'/)
  })
  it('the send core refuses the origin unless it is the template of its own ledger row', () => {
    const core = readFileSync(new URL('./send-message.ts', import.meta.url), 'utf8')
    expect(core).toMatch(/origin === 'logistics_notice'[\s\S]{0,400}messageType !== 'template'[\s\S]{0,300}ctx\.templateName !== templateName[\s\S]{0,120}ctx\.templateLanguage !== templateLanguage[\s\S]{0,120}ctx\.conversationId !== conversationId/)
  })
})
