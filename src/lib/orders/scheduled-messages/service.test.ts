import { beforeEach, describe, expect, it, vi } from 'vitest'

import { ForbiddenError } from '@/lib/auth/account'
import { buildOggOpus } from '@/lib/media/test-support/ogg-fixture'
import { cancelScheduledMessage, createScheduledMessage, listScheduledMessages, readScheduledAudio, updateScheduledMessage } from './service'
import { fakeDb, type Row } from './test-support/fake-db'

const ORDER = '11111111-1111-4111-8111-111111111111'
const CHAT = '44444444-4444-4444-8444-444444444444'
const KEY = '22222222-2222-4222-8222-222222222222'
const later = () => new Date(Date.now() + 3600_000).toISOString()

function setup(over: { phone?: string; enabled?: boolean; access?: boolean; account?: string } = {}) {
  const contact = { id: 'ct', phone: over.phone ?? '51987654321', blocked: false }
  // The caller's client: row-level security already limits it to what this person may see.
  const user = fakeDb({
    order_confirmations: [{ id: ORDER, account_id: 'acc', conversation_id: 'cv', contact_id: 'ct' }],
    conversations: [{ id: 'cv', account_id: 'acc', contact }],
    profiles: [{ user_id: 'seller', full_name: 'Vendedora' }],
  })
  const access = vi.fn(() => ({ data: over.access ?? true, error: null }))
  user.rpcResults.conversation_operational_access = access
  const admin = fakeDb({ order_scheduled_message_settings: [{ account_id: 'acc', enabled: over.enabled ?? true }] })
  const ctx = { supabase: user.db, accountId: over.account ?? 'acc', userId: 'seller' }
  const create = (input: Partial<Parameters<typeof createScheduledMessage>[3]> = {}) =>
    createScheduledMessage(ctx, admin.db, ORDER, { sendAt: later(), body: 'Hola', requestKey: KEY, ...input })
  const rows = () => (admin.tables.order_scheduled_messages ?? []) as Row[]
  return { ctx, user, admin, access, create, rows, id: () => rows()[0].id as string }
}

let t: ReturnType<typeof setup>
beforeEach(() => { t = setup() })

describe('create', () => {
  it('creates once, with the session’s account and author; repeating the request adds nothing', async () => {
    expect(await t.create()).toMatchObject({ ok: true, status: 201 })
    expect(await t.create()).toMatchObject({ ok: true, status: 200 })
    expect(t.rows()).toHaveLength(1)
    expect(t.rows()[0]).toMatchObject({ account_id: 'acc', created_by: 'seller', created_by_name: 'Vendedora', conversation_id: 'cv', contact_id: 'ct', kind: 'text' })
  })

  it('is off unless the account switched it on', async () => {
    const off = setup({ enabled: false })
    expect(await off.create()).toMatchObject({ ok: false, status: 403, error: 'feature_disabled' })
    off.admin.tables.order_scheduled_message_settings = []
    expect(await off.create()).toMatchObject({ error: 'feature_disabled' })
    expect(off.rows()).toHaveLength(0)
  })

  it('refuses a contact without a phone (BSUID only) and says why', async () => {
    const bsuid = setup({ phone: '' })
    expect(await bsuid.create()).toMatchObject({ ok: false, status: 409, error: 'recipient_without_phone' })
  })

  it('refuses a past time, no content, both contents and a bad file', async () => {
    expect(await t.create({ sendAt: new Date(Date.now() - 1000).toISOString() })).toMatchObject({ error: 'invalid_send_at' })
    expect(await t.create({ sendAt: '2026-12-24T10:00' })).toMatchObject({ error: 'invalid_send_at' })
    expect(await t.create({ body: '  ' })).toMatchObject({ error: 'text_or_audio_required' })
    expect(await t.create({ audio: buildOggOpus() })).toMatchObject({ error: 'text_or_audio_required' })
    expect(await t.create({ body: null, audio: new Uint8Array(32) })).toMatchObject({ error: 'audio_format_not_supported' })
    expect(t.admin.files.size).toBe(0)
  })

  it('keeps the audio in the private bucket, under the account', async () => {
    expect(await t.create({ body: null, audio: buildOggOpus() })).toMatchObject({ ok: true })
    expect([...t.admin.files.keys()]).toEqual([expect.stringMatching(/^scheduled-audio\/account-acc\/.+\.ogg$/)])
    expect(t.rows()[0]).toMatchObject({ kind: 'audio', audio_voice: true, body: null })
    expect(await readScheduledAudio(t.ctx, t.admin.db, t.id())).toMatchObject({ ok: true, body: { mime: 'audio/ogg' } })
  })
})

describe('access', () => {
  it('an area without access to the chat cannot create, list, edit, cancel or listen', async () => {
    await t.create({ body: null, audio: buildOggOpus() })
    t.access.mockReturnValue({ data: false, error: null })
    for (const attempt of [
      () => t.create({ requestKey: '33333333-3333-4333-8333-333333333333' }),
      () => listScheduledMessages(t.ctx, t.admin.db, ORDER),
      () => updateScheduledMessage(t.ctx, t.admin.db, t.id(), { version: 1, sendAt: later() }),
      () => cancelScheduledMessage(t.ctx, t.admin.db, t.id(), 1),
      () => readScheduledAudio(t.ctx, t.admin.db, t.id()),
    ]) await expect(attempt()).rejects.toBeInstanceOf(ForbiddenError)
    expect(t.rows()).toHaveLength(1)
    expect(t.rows()[0].status).toBe('scheduled')
  })

  it('another account finds neither the order nor the message', async () => {
    await t.create()
    const other = { ...t.ctx, accountId: 'other' }
    expect(await listScheduledMessages(other, t.admin.db, ORDER)).toMatchObject({ status: 404 })
    expect(await cancelScheduledMessage(other, t.admin.db, t.id(), 1)).toMatchObject({ status: 404 })
    expect(t.rows()[0].status).toBe('scheduled')
  })
})

describe('edit and cancel', () => {
  it('lists, edits and cancels while scheduled', async () => {
    await t.create()
    expect(await updateScheduledMessage(t.ctx, t.admin.db, t.id(), { version: 1, sendAt: later(), body: 'Nuevo' })).toMatchObject({ ok: true })
    const list = await listScheduledMessages(t.ctx, t.admin.db, ORDER)
    expect(list).toMatchObject({ ok: true, body: { enabled: true, blocked: null, messages: [{ body: 'Nuevo', status: 'scheduled', version: 2, created_by_name: 'Vendedora' }] } })
    expect(await cancelScheduledMessage(t.ctx, t.admin.db, t.id(), 2)).toMatchObject({ ok: true })
    expect(t.rows()[0].status).toBe('cancelled')
  })

  it('refuses an old version and anything already reserved or finished', async () => {
    await t.create()
    expect(await cancelScheduledMessage(t.ctx, t.admin.db, t.id(), 9)).toMatchObject({ status: 409, error: 'not_editable' })
    for (const status of ['sending', 'sent', 'uncertain', 'not_sent', 'cancelled']) {
      t.rows()[0].status = status
      expect(await cancelScheduledMessage(t.ctx, t.admin.db, t.id(), 1)).toMatchObject({ error: 'not_editable' })
      expect(await updateScheduledMessage(t.ctx, t.admin.db, t.id(), { version: 1, sendAt: later(), body: 'x' })).toMatchObject({ error: 'not_editable' })
    }
  })

  it('shows a later delivery failure as not sent', async () => {
    await t.create()
    Object.assign(t.rows()[0], { status: 'sent', message_id: 'msg' })
    t.admin.tables.messages = [{ id: 'msg', status: 'failed', delivery_error_code: 131047 }]
    expect(await listScheduledMessages(t.ctx, t.admin.db, ORDER)).toMatchObject({ body: { messages: [{ status: 'not_sent', reason: 'window_closed' }] } })
  })
})

describe('a chat without an order', () => {
  const chat = () => {
    t.user.tables.conversations = [{ id: CHAT, account_id: 'acc', contact: { id: 'ct', phone: '51987654321', blocked: false } }]
    return { conversationId: CHAT }
  }
  const input = () => ({ sendAt: later(), body: 'Hola', requestKey: KEY })

  it('creates once without an order, lists it in the chat and cancels it', async () => {
    const target = chat()
    expect(await createScheduledMessage(t.ctx, t.admin.db, target, input())).toMatchObject({ status: 201 })
    expect(await createScheduledMessage(t.ctx, t.admin.db, target, input())).toMatchObject({ status: 200 })
    expect(t.rows()).toHaveLength(1)
    expect(t.rows()[0]).toMatchObject({ order_id: null, conversation_id: CHAT, contact_id: 'ct' })
    expect(await listScheduledMessages(t.ctx, t.admin.db, target)).toMatchObject({ body: { enabled: true, messages: [{ body: 'Hola' }] } })
    expect(await cancelScheduledMessage(t.ctx, t.admin.db, t.id(), 1)).toMatchObject({ ok: true })
  })

  it('also lists what an order of that chat has pending, and warns when that order is cancelled', async () => {
    const target = chat()
    t.admin.tables.order_scheduled_messages = [{ id: 'm', account_id: 'acc', order_id: ORDER, conversation_id: CHAT, kind: 'text', body: 'Pedido', status: 'scheduled', version: 1, send_at: later() }]
    t.admin.tables.order_cancellations = [{ order_id: ORDER }]
    expect(await listScheduledMessages(t.ctx, t.admin.db, target)).toMatchObject({ body: { order_cancelled: true, messages: [{ body: 'Pedido' }] } })
  })

  it('refuses an area without access to the chat, and another account', async () => {
    const target = chat()
    t.access.mockReturnValue({ data: false, error: null })
    await expect(createScheduledMessage(t.ctx, t.admin.db, target, input())).rejects.toBeInstanceOf(ForbiddenError)
    t.access.mockReturnValue({ data: true, error: null })
    expect(await createScheduledMessage({ ...t.ctx, accountId: 'other' }, t.admin.db, target, input())).toMatchObject({ status: 404 })
    expect(t.rows()).toHaveLength(0)
  })
})

// The database rules are proven in supabase/ci/bsuid-scheduled-messages-test.sql; here the answers are simulated.
describe('contact with a hidden number', () => {
  function hidden(eligible = 'ok', grant = 'ok') {
    const s = setup({ phone: '' })
    const eligibility = vi.fn(() => ({ data: eligible, error: null }))
    const authorize = vi.fn(() => ({ data: grant, error: null }))
    s.admin.rpcResults.bsuid_scheduled_eligible = eligibility
    s.admin.rpcResults.bsuid_scheduled_authorize = authorize
    return { ...s, eligibility, authorize }
  }

  it('schedules and grants this person, row and version', async () => {
    const h = hidden()
    expect(await h.create()).toMatchObject({ ok: true, status: 201 })
    expect(h.eligibility).toHaveBeenCalledWith({ p_account_id: 'acc', p_contact_id: 'ct' })
    expect(h.authorize).toHaveBeenCalledWith({ p_account_id: 'acc', p_message_id: h.id(), p_user_id: 'seller', p_version: 1 })
    expect(await listScheduledMessages(h.ctx, h.admin.db, ORDER)).toMatchObject({ body: { blocked: null } })
  })

  it('a contact with a phone never asks for a grant', async () => {
    const authorize = vi.fn(() => ({ data: 'ok', error: null }))
    t.admin.rpcResults.bsuid_scheduled_authorize = authorize
    t.admin.rpcResults.bsuid_scheduled_eligible = authorize
    await t.create()
    await updateScheduledMessage(t.ctx, t.admin.db, t.id(), { version: 1, sendAt: later(), body: 'Otro' })
    expect(authorize).not.toHaveBeenCalled()
  })

  it.each([
    ['no_active_bsuid', 'recipient_without_phone'],
    ['switch_off', 'recipient_hidden_not_authorized'],
    ['contact_not_found', 'recipient_hidden_not_authorized'],
  ])('%s: nothing is scheduled', async (verdict, error) => {
    const h = hidden(verdict)
    expect(await h.create()).toMatchObject({ ok: false, status: 409, error })
    expect(await listScheduledMessages(h.ctx, h.admin.db, ORDER)).toMatchObject({ body: { blocked: error } })
    expect(h.rows()).toHaveLength(0)
  })

  it('without the migration it stays blocked', async () => {
    expect(await setup({ phone: '' }).create()).toMatchObject({ error: 'recipient_without_phone' })
  })

  it('a refused grant leaves no row behind', async () => {
    const h = hidden('ok', 'author_not_member')
    expect(await h.create({ body: null, audio: buildOggOpus() })).toMatchObject({ ok: false, status: 409, error: 'recipient_hidden_not_authorized' })
    expect(h.rows()).toHaveLength(0)
  })

  it('a repeated submission is not reported as done without its grant', async () => {
    const h = hidden()
    await h.create()
    h.authorize.mockReturnValue({ data: 'switch_off', error: null })
    expect(await h.create()).toMatchObject({ ok: false, error: 'recipient_hidden_not_authorized' })
  })

  it('audio: create, listen, edit (new grant for the new version) and cancel follow the same chat access', async () => {
    const h = hidden()
    await h.create({ body: null, audio: buildOggOpus() })
    expect(await readScheduledAudio(h.ctx, h.admin.db, h.id())).toMatchObject({ ok: true })
    expect(await updateScheduledMessage(h.ctx, h.admin.db, h.id(), { version: 1, sendAt: later() })).toMatchObject({ ok: true })
    expect(h.authorize).toHaveBeenLastCalledWith(expect.objectContaining({ p_version: 2 }))
    h.access.mockReturnValue({ data: false, error: null })
    for (const attempt of [
      () => h.create({ requestKey: '33333333-3333-4333-8333-333333333333' }),
      () => readScheduledAudio(h.ctx, h.admin.db, h.id()),
      () => updateScheduledMessage(h.ctx, h.admin.db, h.id(), { version: 2, sendAt: later() }),
      () => cancelScheduledMessage(h.ctx, h.admin.db, h.id(), 2),
    ]) await expect(attempt()).rejects.toBeInstanceOf(ForbiddenError)
    h.access.mockReturnValue({ data: true, error: null })
    expect(await cancelScheduledMessage(h.ctx, h.admin.db, h.id(), 2)).toMatchObject({ ok: true })
  })

  it('switched off later: it cannot be edited, it can still be cancelled', async () => {
    const h = hidden()
    await h.create()
    h.eligibility.mockReturnValue({ data: 'switch_off', error: null })
    expect(await updateScheduledMessage(h.ctx, h.admin.db, h.id(), { version: 1, sendAt: later(), body: 'x' })).toMatchObject({ error: 'recipient_hidden_not_authorized' })
    expect(h.rows()[0]).toMatchObject({ body: 'Hola' })
    expect(await cancelScheduledMessage(h.ctx, h.admin.db, h.id(), 1)).toMatchObject({ ok: true })
  })
})
