// A hidden-number contact: real dispatcher and send core; Meta and the database are simulated. The simulated grant keeps the one
// rule the application depends on (spent once, for one claim); the SQL rules are proven in supabase/ci/bsuid-scheduled-messages-test.sql.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('@/lib/flows/followup-roles', () => ({ pauseRunsForSellerMessage: vi.fn() }))
const admin = vi.hoisted(() => ({ db: null as unknown }))
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => admin.db }))

import { encrypt } from '@/lib/whatsapp/encryption'
import { resetBsuidScopeCache } from '@/lib/whatsapp/bsuid-flow-auth'
import { sendMessageToConversation } from '@/lib/whatsapp/send-message'
import { dispatchOne, type ScheduledClaim } from './dispatcher'
import { fakeDb, type Row } from './test-support/fake-db'

const ACC = '11111111-1111-4111-8111-111111111111'
const BSUID = 'PE.synthetic123'
const NOW = new Date('2026-12-24T15:00:00Z')
const meta = vi.fn()

beforeEach(() => {
  resetBsuidScopeCache()
  vi.stubEnv('WHATSAPP_OUTBOUND_TRANSPORT', 'meta')
  meta.mockReset()
  meta.mockImplementation(async () => Response.json({ messages: [{ id: 'wamid.1' }] }))
  vi.stubGlobal('fetch', meta)
  vi.spyOn(console, 'warn').mockImplementation(() => {})
  vi.spyOn(console, 'error').mockImplementation(() => {})
})
afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs(); vi.restoreAllMocks() })

function setup(over: { pilot?: boolean; identity?: Row | null; verdict?: string; kind?: 'text' | 'audio'; blocked?: boolean; lastInboundHours?: number } = {}) {
  const kind = over.kind ?? 'text'
  const claim: ScheduledClaim = {
    id: 'm1', account_id: ACC, contact_id: 'ct', conversation_id: 'cv', kind, body: kind === 'text' ? 'Hola' : null,
    audio_path: kind === 'audio' ? `account-${ACC}/original.ogg` : null, audio_mime: kind === 'audio' ? 'audio/ogg' : null,
    audio_voice: kind === 'audio', send_at: NOW.toISOString(), created_by: 'seller', claim_token: 'tk', attempts: 1,
  }
  const identity = over.identity === undefined ? { account_id: ACC, contact_id: 'ct', kind: 'bsuid', value: BSUID, superseded_at: null } : over.identity
  const fake = fakeDb({
    order_scheduled_messages: [{ ...claim, status: 'sending' }],
    conversations: [{ id: 'cv', account_id: ACC, contact_id: 'ct', contact: { id: 'ct', phone: '', blocked: over.blocked ?? false }, unread_count: 3 }],
    whatsapp_config: [{ account_id: ACC, phone_number_id: '100001', waba_id: '200002', access_token: encrypt('token') }],
    bsuid_pilot_scopes: over.pilot === false ? [] : [{ account_id: ACC, phone_number_id: '100001', waba_id: '200002', enabled: true }],
    contact_identities: identity ? [identity] : [],
    bsuid_scheduled_authorizations: [],
    messages: [{ id: 'in', conversation_id: 'cv', sender_type: 'customer', created_at: new Date(NOW.getTime() - (over.lastInboundHours ?? 1) * 3600_000).toISOString() }],
  })
  // `is('superseded_at', null)` is not part of the small fake: superseded rows are removed here instead.
  fake.tables.contact_identities = fake.tables.contact_identities.filter((r) => r.superseded_at === null)
  const from = fake.db.from
  fake.db.from = (name: string) => { const q = from(name); q.is = () => q; return q }
  admin.db = fake.db
  fake.files.set(`scheduled-audio/account-${ACC}/original.ogg`, new Uint8Array([1]))
  const check = vi.fn((args: Row) => {
    const grants = fake.tables.bsuid_scheduled_authorizations
    if (over.verdict) return { data: over.verdict, error: null }
    if (grants.some((g) => g.message_id === args.p_message_id)) return { data: 'not_authorized', error: null }
    grants.push({ id: 'g1', message_id: args.p_message_id, consumed_claim_token: args.p_claim_token })
    return { data: 'ok', error: null }
  })
  fake.rpcResults.bsuid_scheduled_send_check = check
  const row = () => fake.tables.order_scheduled_messages[0] as Row
  const run = () => dispatchOne(fake.db, claim, { now: () => NOW })
  return { ...fake, claim, check, row, run }
}
const sent = () => JSON.parse(meta.mock.calls[0][1].body as string)

describe('authorized', () => {
  it('text goes once, to the BSUID and never to a number, with the grant of this row and claim', async () => {
    const t = setup()
    expect(await t.run()).toBe('sent')
    expect(meta).toHaveBeenCalledTimes(1)
    expect(sent()).toMatchObject({ recipient: BSUID, type: 'text', text: { body: 'Hola' } })
    expect(sent()).not.toHaveProperty('to')
    expect(t.check).toHaveBeenCalledWith({ p_account_id: ACC, p_contact_id: 'ct', p_message_id: 'm1', p_conversation_id: 'cv', p_claim_token: 'tk', p_bsuid: BSUID, p_kind: 'text', p_body: 'Hola' })
    expect(t.row()).toMatchObject({ status: 'sent' })
    expect(t.tables.conversations[0].unread_count).toBe(3)
  })

  it('audio goes once as a voice note', async () => {
    const t = setup({ kind: 'audio' })
    expect(await t.run()).toBe('sent')
    expect(sent()).toMatchObject({ recipient: BSUID, type: 'audio', audio: { voice: true } })
  })

  it('two workers on the same claim: one send, one grant spent', async () => {
    const t = setup()
    const outcomes = await Promise.all([t.run(), t.run()])
    expect(meta).toHaveBeenCalledTimes(1)
    expect(t.tables.bsuid_scheduled_authorizations).toHaveLength(1)
    expect(outcomes).toContain('sent')
  })
})

describe('refused: Meta is never called', () => {
  it.each([
    'not_authorized', 'authorization_expired', 'authorization_binding_mismatch', 'claim_mismatch', 'identity_mismatch', 'switch_off', 'window_closed', 'contact_blocked', 'rate_limited',
  ])('database says %s', async (verdict) => {
    const t = setup({ verdict })
    expect(await t.run()).toBe('not_sent')
    expect(meta).not.toHaveBeenCalled()
    expect(t.row()).toMatchObject({ status: 'not_sent', reason: 'bsuid_send_blocked', failure_detail: null })
  })

  it('pilot off for the number', async () => {
    const t = setup({ pilot: false })
    expect(await t.run()).toBe('not_sent')
    expect(meta).not.toHaveBeenCalled()
    expect(t.check).not.toHaveBeenCalled()
  })

  it.each([
    ['no identity', null],
    ['superseded identity', { account_id: ACC, contact_id: 'ct', kind: 'bsuid', value: BSUID, superseded_at: '2026-12-01' }],
    ['identity of another account', { account_id: 'other', contact_id: 'ct', kind: 'bsuid', value: BSUID, superseded_at: null }],
  ])('%s', async (_name, identity) => {
    const t = setup({ identity })
    expect(await t.run()).toBe('not_sent')
    expect(meta).not.toHaveBeenCalled()
    expect(t.check).not.toHaveBeenCalled()
  })

  it('blocked contact and closed window', async () => {
    const blocked = setup({ blocked: true })
    expect(await blocked.run()).toBe('not_sent')
    const closed = setup({ lastInboundHours: 25 })
    expect(await closed.run()).toBe('not_sent')
    expect(closed.row()).toMatchObject({ reason: 'window_closed' })
    expect(meta).not.toHaveBeenCalled()
    expect(closed.check).not.toHaveBeenCalled()
  })

  it('the origin cannot carry other content, and nothing else automatic reaches the BSUID', async () => {
    const t = setup()
    const context = { messageId: 'm1', claimToken: 'tk', conversationId: 'cv', kind: 'text' as const, body: 'Hola' }
    await expect(sendMessageToConversation(t.db, ACC, { conversationId: 'cv', messageType: 'text', contentText: 'Otra cosa', origin: 'scheduled_message', scheduledMessage: context }))
      .rejects.toMatchObject({ code: 'bsuid_send_blocked' })
    await expect(sendMessageToConversation(t.db, ACC, { conversationId: 'cv', messageType: 'text', contentText: 'Hola' }))
      .rejects.toMatchObject({ code: 'bsuid_send_blocked' })
    expect(meta).not.toHaveBeenCalled()
    expect(t.check).not.toHaveBeenCalled()
  })
})

describe('after the grant is spent', () => {
  it('unknown outcome: uncertain, not sent again, no other grant', async () => {
    const t = setup()
    meta.mockRejectedValue(new Error('network'))
    expect(await t.run()).toBe('uncertain')
    expect(await t.run()).toBe('skipped')
    expect(meta).toHaveBeenCalledTimes(1)
    expect(t.tables.bsuid_scheduled_authorizations).toHaveLength(1)
    expect(t.row()).toMatchObject({ status: 'uncertain' })
  })

  it('Meta says slow down: not retried, because the grant covered one call', async () => {
    const t = setup()
    meta.mockImplementation(async () => Response.json({ error: { code: 130429, message: 'rate' } }, { status: 429 }))
    expect(await t.run()).toBe('not_sent')
    expect(t.row()).toMatchObject({ status: 'not_sent', reason: 'meta_rate_limited' })
  })
})
