// The dispatcher with the REAL send core; only Meta (global fetch) and the database are simulated. Nothing leaves the machine.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('@/lib/flows/followup-roles', () => ({ pauseRunsForSellerMessage: vi.fn() }))

import { encrypt } from '@/lib/whatsapp/encryption'
import { dispatchOne, dispatchScheduledMessages, purgeScheduledAudio, type ScheduledClaim } from './dispatcher'
import { fakeDb, type Row } from './test-support/fake-db'

const ACC = 'acc'
const NOW = new Date('2026-12-24T15:00:00Z')
const hoursAgo = (h: number) => new Date(NOW.getTime() - h * 3600_000).toISOString()
const meta = vi.fn()

beforeEach(() => {
  meta.mockReset()
  meta.mockImplementation(async () => Response.json({ messages: [{ id: 'wamid.1' }] }))
  vi.stubGlobal('fetch', meta)
})
afterEach(() => vi.unstubAllGlobals())

function setup(lastInboundHours: number | null = 1, over: Partial<ScheduledClaim> = {}) {
  const claim: ScheduledClaim = {
    id: 'm1', account_id: ACC, contact_id: 'ct', conversation_id: 'cv', kind: 'text', body: 'Hola, ¿coordinamos el pago?',
    audio_path: null, audio_mime: null, audio_voice: false, send_at: NOW.toISOString(), created_by: 'seller', claim_token: 'tk', attempts: 1, ...over,
  }
  const contact = { id: 'ct', phone: '51987654321', blocked: false }
  const fake = fakeDb({
    order_scheduled_messages: [{ ...claim, status: 'sending' }],
    conversations: [{ id: 'cv', account_id: ACC, contact_id: 'ct', contact, unread_count: 3 }],
    whatsapp_config: [{ account_id: ACC, phone_number_id: '1', access_token: encrypt('token') }],
    messages: lastInboundHours === null ? [] : [{ id: 'in', conversation_id: 'cv', sender_type: 'customer', created_at: hoursAgo(lastInboundHours) }],
  })
  const row = () => fake.tables.order_scheduled_messages[0] as Row
  const run = () => dispatchOne(fake.db, claim, { now: () => NOW })
  return { ...fake, claim, row, run, contact }
}
const sentBody = () => JSON.parse(meta.mock.calls[0][1].body as string)
const metaError = (status: number, code: number) => meta.mockImplementation(async () => Response.json({ error: { code, message: `error ${code}` } }, { status }))

describe('window', () => {
  it('open: sends once through the central flow and records it, without touching unread messages', async () => {
    const t = setup()
    expect(await t.run()).toBe('sent')
    expect(meta).toHaveBeenCalledTimes(1)
    expect(sentBody()).toMatchObject({ type: 'text', text: { body: 'Hola, ¿coordinamos el pago?' } })
    expect(t.row()).toMatchObject({ status: 'sent', claim_token: null })
    expect(t.tables.messages.at(-1)).toMatchObject({ sender_type: 'agent', sender_id: 'seller', message_id: 'wamid.1' })
    expect(t.tables.conversations[0].unread_count).toBe(3)
  })

  it.each([[23.9, 'sent'], [23.95, 'not_sent'], [25, 'not_sent'], [null, 'not_sent']])('last message %s h ago -> %s', async (hours, outcome) => {
    const t = setup(hours)
    expect(await t.run()).toBe(outcome)
    if (outcome === 'not_sent') {
      expect(meta).not.toHaveBeenCalled()
      expect(t.row()).toMatchObject({ status: 'not_sent', reason: 'window_closed' })
    }
  })

  it('a reply, a payment or a confirmation before the time does not cancel anything', async () => {
    const t = setup(0.01)
    t.tables.order_payments = [{ order_id: 'o', amount: 100 }]
    t.tables.order_confirmations = [{ id: 'o', confirmed_at: NOW.toISOString() }]
    expect(await t.run()).toBe('sent')
  })

  it('if the window cannot be read nothing is sent and it is retried', async () => {
    const t = setup()
    t.errors['select:messages'] = { code: 'XX', message: 'down' }
    expect(await t.run()).toBe('retried')
    expect(meta).not.toHaveBeenCalled()
    expect(t.row()).toMatchObject({ status: 'scheduled', reason: 'preparation_failed' })
  })
})

describe('failures', () => {
  it('a clear rejection is recorded with Meta’s reason and not retried', async () => {
    const t = setup()
    metaError(400, 131026)
    expect(await t.run()).toBe('not_sent')
    expect(t.row()).toMatchObject({ status: 'not_sent', reason: 'meta_rejected', failure_detail: '131026: error 131026' })
  })

  it('131047 is the closed window', async () => {
    const t = setup()
    metaError(400, 131047)
    await t.run()
    expect(t.row()).toMatchObject({ status: 'not_sent', reason: 'window_closed' })
  })

  it.each([
    ['a network failure', () => meta.mockRejectedValue(new TypeError('fetch failed'))],
    ['an unreadable answer', () => meta.mockImplementation(async () => new Response('<html>', { status: 200 }))],
    ['a server error', () => metaError(500, 131016)],
    ['Meta’s generic error', () => metaError(400, 131000)],
  ])('%s is “por confirmar” and never resent', async (_name, arrange) => {
    const t = setup()
    arrange()
    expect(await t.run()).toBe('uncertain')
    expect(t.row()).toMatchObject({ status: 'uncertain', reason: 'send_unconfirmed' })
    expect(meta).toHaveBeenCalledTimes(1)
  })

  it('accepted by Meta but not saved locally is uncertain', async () => {
    const t = setup()
    t.errors['insert:messages'] = { code: 'XX', message: 'down' }
    expect(await t.run()).toBe('uncertain')
  })

  it('a rate limit is retried with backoff, up to the limit', async () => {
    const t = setup()
    metaError(429, 130429)
    expect(await t.run()).toBe('retried')
    expect(t.row()).toMatchObject({ status: 'scheduled', reason: 'meta_rate_limited', send_started_at: null, next_attempt_at: '2026-12-24T15:02:00.000Z' })
    const last = setup(1, { attempts: 3 })
    expect(await last.run()).toBe('not_sent')
    expect(last.row()).toMatchObject({ status: 'not_sent', reason: 'meta_rate_limited' })
  })

  it('no retry that would leave more than the 15 minute margin', async () => {
    const t = setup(1, { send_at: new Date(NOW.getTime() - 14 * 60_000).toISOString() })
    metaError(429, 130429)
    expect(await t.run()).toBe('not_sent')
  })

  it('a worker that lost the row does not send', async () => {
    const t = setup()
    t.row().claim_token = 'somebody-else'
    expect(await t.run()).toBe('skipped')
    expect(meta).not.toHaveBeenCalled()
  })

  it('a blocked contact receives nothing', async () => {
    const t = setup()
    t.contact.blocked = true
    expect(await t.run()).toBe('not_sent')
    expect(t.row()).toMatchObject({ reason: 'contact_blocked' })
    expect(meta).not.toHaveBeenCalled()
  })
})

describe('audio', () => {
  const audio = { kind: 'audio' as const, body: null, audio_path: `account-${ACC}/a.ogg`, audio_mime: 'audio/ogg', audio_voice: true }
  const copy = `chat-media/account-${ACC}/scheduled-m1.ogg`

  it('is copied to the history storage and sent as a voice note', async () => {
    const t = setup(1, audio)
    t.files.set(`scheduled-audio/account-${ACC}/a.ogg`, new Uint8Array([1, 2]))
    expect(await t.run()).toBe('sent')
    expect(t.files.has(copy)).toBe(true)
    const url = `https://storage.test/storage/v1/object/public/${copy}`
    expect(sentBody()).toMatchObject({ type: 'audio', audio: { link: url, voice: true } })
    expect(t.tables.messages.at(-1)).toMatchObject({ content_type: 'audio', media_url: url })
  })

  it('closed window: the audio stays private', async () => {
    const t = setup(30, audio)
    t.files.set(`scheduled-audio/account-${ACC}/a.ogg`, new Uint8Array([1]))
    await t.run()
    expect(t.files.has(copy)).toBe(false)
  })

  it('a rejected send removes the unused copy; an unknown outcome keeps it', async () => {
    for (const [status, code, kept] of [[400, 131026, false], [500, 1, true]] as const) {
      const t = setup(1, audio)
      t.files.set(`scheduled-audio/account-${ACC}/a.ogg`, new Uint8Array([1]))
      metaError(status, code)
      await t.run()
      expect(t.files.has(copy)).toBe(kept)
    }
  })

  it('purge: removes queued files, keeps a copy that a message uses, ignores other folders', async () => {
    const used = `account-${ACC}/used.ogg`
    const t = fakeDb({
      order_scheduled_message_purges: [
        { id: 1, account_id: ACC, bucket: 'scheduled-audio', path: `account-${ACC}/old.ogg`, attempts: 0, purge_after: '2000-01-01' },
        { id: 2, account_id: ACC, bucket: 'chat-media', path: used, attempts: 0, purge_after: '2000-01-01' },
        { id: 3, account_id: ACC, bucket: 'scheduled-audio', path: 'account-other/x.ogg', attempts: 0, purge_after: '2000-01-01' },
        { id: 4, account_id: ACC, bucket: 'scheduled-audio', path: `account-${ACC}/later.ogg`, attempts: 0, purge_after: '2999-01-01' },
      ],
      messages: [{ id: 'x', media_url: `https://storage.test/storage/v1/object/public/chat-media/${used}` }],
    })
    for (const f of [`scheduled-audio/account-${ACC}/old.ogg`, `chat-media/${used}`, 'scheduled-audio/account-other/x.ogg', `scheduled-audio/account-${ACC}/later.ogg`]) t.files.set(f, new Uint8Array([1]))
    expect(await purgeScheduledAudio(t.db)).toBe(1)
    expect([...t.files.keys()].sort()).toEqual([`chat-media/${used}`, 'scheduled-audio/account-other/x.ogg', `scheduled-audio/account-${ACC}/later.ogg`].sort())
  })
})

describe('pass', () => {
  it('claims one at a time until nothing is due; without the migration it does nothing', async () => {
    const t = setup()
    const queue = [t.claim]
    t.rpcResults.claim_order_scheduled_messages = () => ({ data: queue.splice(0, 1), error: null })
    expect(await dispatchScheduledMessages({ db: t.db, now: () => NOW })).toBe(1)
    expect(meta).toHaveBeenCalledTimes(1)
    expect(await dispatchScheduledMessages({ db: fakeDb().db })).toBe(0)
  })
})
