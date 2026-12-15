import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { readFileSync } from 'node:fs'
import { createInMemoryDb } from '@/test/in-memory-db'
import { resetBsuidScopeCache } from './bsuid-flow-auth'

const h = vi.hoisted(() => ({ db: null as unknown as import('@/test/in-memory-db').InMemoryDb }))
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => h.db.client }))
import { resolveContactTarget } from './recipient'

const ACC = 'aaaaaaaa-0000-4000-8000-00000000000a'
const BSUID = 'PE.QA0000000000001'
const PN = '1000000000000001'
const WABA = '3000000000000001'
const manual = { origin: 'manual_reply' as const, actor: { userId: 'agent-1' }, manualTemplate: true }
let verdict: boolean | null
let error: boolean
let checks: number

function world(opts: { phone?: string; blocked?: boolean; pilot?: boolean } = {}) {
  h.db = createInMemoryDb({ whatsapp_config: [{ id: 'cfg', account_id: ACC, phone_number_id: PN, waba_id: WABA }] })
  h.db.tables.contacts.push({ id: 'contact-1', account_id: ACC, phone: opts.phone ?? '', blocked: !!opts.blocked })
  h.db.tables.contact_identities.push({ id: 'identity-1', account_id: ACC, contact_id: 'contact-1', kind: 'bsuid', value: BSUID, superseded_at: null, send_authorized_remaining: 0 })
  h.db.tables.profiles = [{ id: 'profile-1', user_id: 'agent-1', account_id: ACC, account_role: 'agent' }]
  if (opts.pilot === false) delete process.env.WHATSAPP_BSUID_PILOT
  else process.env.WHATSAPP_BSUID_PILOT = `${ACC}:${PN}:${WABA}`
  const client = h.db.client as unknown as { rpc: (name: string, args: Record<string, unknown>) => Promise<unknown> }
  const original = client.rpc.bind(client)
  client.rpc = async (name, args) => {
    if (name === 'bsuid_manual_template_send_check') {
      checks++
      expect(args).toEqual({ p_account_id: ACC, p_contact_id: 'contact-1' })
      return error ? { data: null, error: { code: 'XX000' } } : { data: verdict, error: null }
    }
    return original(name, args)
  }
}
const target = (opts: Parameters<typeof resolveContactTarget>[3] = manual, phone = '') =>
  resolveContactTarget(h.db.client as never, ACC, { id: 'contact-1', phone }, opts)

beforeEach(() => {
  verdict = true; error = false; checks = 0
  resetBsuidScopeCache()
  vi.spyOn(console, 'warn').mockImplementation(() => {})
})
afterEach(() => { delete process.env.WHATSAPP_BSUID_PILOT; vi.restoreAllMocks() })

describe('BSUID-SEND-01: manual templates only', () => {
  it('allows an authorized agent template without a saved phone', async () => {
    world()
    expect(await target()).toEqual({ kind: 'bsuid', bsuid: BSUID })
    expect(checks).toBe(1)
    expect(h.db.tables.contacts[0].phone).toBe('')
  })
  it('fails closed when policy is off or RPC fails', async () => {
    world(); verdict = false
    await expect(target()).rejects.toMatchObject({ code: 'bsuid_not_authorized' })
    error = true
    await expect(target()).rejects.toMatchObject({ code: 'bsuid_check_failed' })
  })
  it('does not bypass the account/number BSUID switch', async () => {
    world({ pilot: false })
    await expect(target()).rejects.toMatchObject({ code: 'bsuid_disabled' })
    expect(checks).toBe(0)
  })
  it('does not bypass actor authentication or account role checks', async () => {
    world()
    await expect(target({ origin: 'manual_reply', manualTemplate: true })).rejects.toMatchObject({ code: 'bsuid_automated_blocked' })
    h.db.tables.profiles[0].account_id = 'another-account'
    await expect(target()).rejects.toMatchObject({ code: 'bsuid_not_authorized' })
    expect(checks).toBe(0)
  })
  it('a phone stays on the existing no-RPC path', async () => {
    world({ phone: '51900000001' })
    expect(await target(manual, '51900000001')).toEqual({ kind: 'phone', phone: '51900000001' })
    expect(checks).toBe(0)
  })
  it('automatic and flow origins cannot claim manual-template permission', async () => {
    world()
    await expect(target({ origin: 'automated', manualTemplate: true })).rejects.toMatchObject({ code: 'bsuid_automated_blocked' })
    await expect(target({ origin: 'flow', manualTemplate: true })).rejects.toMatchObject({ code: 'bsuid_automated_blocked' })
    expect(checks).toBe(0)
  })
  it('an ordinary manual text uses its original credit rule', async () => {
    world()
    await expect(target({ origin: 'manual_reply', actor: { userId: 'agent-1' } })).rejects.toMatchObject({ code: 'bsuid_not_authorized' })
    expect(checks).toBe(0)
  })
  it('the send core only sets the new flag for manual templates', () => {
    const src = readFileSync(new URL('./send-message.ts', import.meta.url), 'utf8')
    expect(src).toContain("manualTemplate: origin === 'manual_reply' && messageType === 'template'")
    const migration = readFileSync(new URL('../../../supabase/migrations/20270203000000_bsuid_manual_templates.sql', import.meta.url), 'utf8')
    expect(migration).toContain('DEFAULT false')
    expect(migration).toContain('GRANT EXECUTE ON FUNCTION public.bsuid_manual_template_send_check(uuid, uuid) TO service_role')
    expect(migration).toContain('pg_advisory_xact_lock')
  })
})
