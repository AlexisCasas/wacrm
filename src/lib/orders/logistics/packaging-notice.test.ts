import { beforeEach, describe, expect, it, vi } from 'vitest'

import { ForbiddenError } from '@/lib/auth/account'
import { attemptState, getPackagingNotice, inspectPhoto, sendPackagingNotice, uploadPackagingPhoto } from '@/lib/orders/logistics/packaging-notice'
import { PACKAGING_PHOTO_MAX_BYTES } from '@/lib/orders/logistics/packaging-notice-shared'
import { SendMessageError } from '@/lib/whatsapp/send-message'

const access = vi.hoisted(() => vi.fn())
vi.mock('@/lib/conversations/operational-access', () => ({ assertConversationOperationalAccess: access }))
const template = vi.hoisted(() => vi.fn())
vi.mock('@/lib/whatsapp/template-body', async (original) => ({ ...(await original<object>()), resolveTemplateRow: template }))
vi.mock('@/lib/orders/confirmed-orders', () => ({
  CONFIRMED_ORDER_COLUMNS: 'id',
  CONFIRMED_ITEM_COLUMNS: 'id',
  toOrder: () => ({ customer_name: 'Ana', product_summary: 'Zapatos', quantity: 1, total: 10, destination: 'Piura', seller_name: 'S' }),
}))

const ORDER = '11111111-1111-4111-8111-111111111111'
const ACC = '22222222-2222-4222-8222-222222222222'
const ctx = { supabase: {} as never, userId: 'u1', accountId: ACC }
const APPROVED = {
  row: { body_text: 'Hola {{1}}, tu pedido de {{2}} a {{3}}.', header_type: 'image', status: 'APPROVED', category: 'Utility' },
  language: 'es',
  malformed: false,
}

const png = (color = 2, depth = 8) => {
  const b = new Uint8Array(64)
  b.set([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52, 0, 0, 0, 1, 0, 0, 0, 1, depth, color])
  b.set([0x49, 0x45, 0x4e, 0x44], 56)
  return b
}
const jpeg = (components = 3) => new Uint8Array([0xff, 0xd8, 0xff, 0xc0, 0, 17, 8, 0, 1, 0, 1, components, 0, 0, 0, 0, 0, 0, 0, 0, 0])

/** Admin client double: rpc answers by name, tables answer by name. */
function fakeAdmin(rpc: Record<string, unknown> = {}) {
  const calls: Array<[string, Record<string, unknown>]> = []
  const answers: Record<string, unknown> = {
    packaging_notice_state: { scope: null, refusal: null },
    register_packaging_photo: { ok: true, created: true, photo_id: 'p1' },
    begin_packaging_notice: { ok: true, replay: false, notice_id: 'n1', conversation_id: 'c1', storage_path: 'account-x/p.jpg' },
    mark_packaging_notice_sending: { ok: true },
    finish_packaging_notice: { ok: true },
    ...rpc,
  }
  const rows: Record<string, unknown> = {
    order_confirmations: { conversation_id: 'c1', dni: null },
    order_logistics_settings: {
      packaging_notice_template_name: 'pedido_embalaje_foto',
      packaging_notice_template_language: 'es',
      packaging_notice_template_params: ['customer_name', 'product', 'destination'],
    },
    order_confirmation_items: [],
    order_packaging_photos: null,
    order_packaging_notices: [],
    order_packaging_delivery_failures: [],
    messages: [],
  }
  const upload = vi.fn(async () => ({ error: null }))
  const remove = vi.fn(async () => ({ error: null }))
  const admin = {
    rpc: vi.fn(async (name: string, args: Record<string, unknown>) => {
      calls.push([name, args])
      return { data: answers[name], error: null }
    }),
    from: (table: string) => {
      const result = () => ({ data: rows[table], error: null })
      const q: Record<string, unknown> = {}
      for (const m of ['select', 'eq', 'in', 'order', 'limit']) q[m] = () => q
      q.maybeSingle = async () => result()
      q.then = (resolve: (v: unknown) => unknown) => resolve(result())
      return q
    },
    storage: { from: () => ({ upload, remove, createSignedUrl: async () => ({ data: { signedUrl: 'https://signed' }, error: null }) }) },
  }
  return { admin: admin as never, calls, rows, upload, remove, finished: () => calls.filter(([n]) => n === 'finish_packaging_notice').map(([, a]) => a) }
}
const sendOk = () => vi.fn(async () => ({ messageId: 'm1', whatsappMessageId: 'wamid.1' }))

beforeEach(() => {
  access.mockReset().mockResolvedValue(undefined)
  template.mockReset().mockResolvedValue(APPROVED)
})

describe('the photo is validated from its bytes', () => {
  it('accepts real 8 bit colour JPG and PNG', () => {
    expect(inspectPhoto(png())).toBe('image/png')
    expect(inspectPhoto(png(6))).toBe('image/png')
    expect(inspectPhoto(jpeg())).toBe('image/jpeg')
  })
  it('refuses anything else', () => {
    expect(inspectPhoto(png(3))).toBeNull() // palette
    expect(inspectPhoto(png(2, 16))).toBeNull()
    expect(inspectPhoto(jpeg(4))).toBeNull() // CMYK
    expect(inspectPhoto(new Uint8Array([0xff, 0xd8, 0xff, 1, 2, 3, 4, 5, 6, 7, 8, 9]))).toBeNull()
    expect(inspectPhoto(new TextEncoder().encode('%PDF-1.7 ...'))).toBeNull()
    expect(inspectPhoto(new TextEncoder().encode('RIFF0000WEBPVP8 '))).toBeNull()
  })
  it('enforces 5 MB before storing anything', async () => {
    const f = fakeAdmin()
    const big = new Uint8Array(PACKAGING_PHOTO_MAX_BYTES + 1)
    big.set(jpeg())
    expect(await uploadPackagingPhoto(ctx, f.admin, ORDER, { fileName: 'a.jpg', bytes: big, requestKey: 'k' })).toMatchObject({ status: 413 })
    const exact = big.subarray(0, PACKAGING_PHOTO_MAX_BYTES)
    expect(await uploadPackagingPhoto(ctx, f.admin, ORDER, { fileName: 'a.jpg', bytes: exact, requestKey: 'k' })).toMatchObject({ status: 201 })
  })
  it('stores nothing when the order is not eligible, and removes the object when the database refuses', async () => {
    const closed = fakeAdmin({ packaging_notice_state: { scope: null, refusal: 'voucher_required' } })
    expect(await uploadPackagingPhoto(ctx, closed.admin, ORDER, { fileName: 'a.jpg', bytes: jpeg(), requestKey: 'k' })).toMatchObject({ error: 'voucher_required' })
    expect(closed.upload).not.toHaveBeenCalled()
    const late = fakeAdmin({ register_packaging_photo: { ok: false, reason: 'in_progress' } })
    expect(await uploadPackagingPhoto(ctx, late.admin, ORDER, { fileName: 'a.jpg', bytes: jpeg(), requestKey: 'k' })).toMatchObject({ error: 'in_progress' })
    expect(late.remove).toHaveBeenCalled()
  })
})

describe('sending', () => {
  it('sends the new template with the photo, preserving the chat state, and records it as accepted', async () => {
    const f = fakeAdmin()
    const send = sendOk()
    expect(await sendPackagingNotice(ctx, f.admin, ORDER, 'k', { sendMessage: send })).toMatchObject({ ok: true, body: { status: 'accepted' } })
    expect(send).toHaveBeenCalledWith(ctx.supabase, ACC, expect.objectContaining({
      templateName: 'pedido_embalaje_foto',
      templateLanguage: 'es',
      templateParams: ['Ana', 'Zapatos', 'Piura'],
      templateMessageParams: { body: ['Ana', 'Zapatos', 'Piura'], headerMediaUrl: 'https://signed' },
      preserveConversationState: true,
    }))
    expect(f.finished()).toEqual([expect.objectContaining({ p_outcome: 'accepted', p_message_row_id: 'm1', p_wamid: 'wamid.1' })])
  })
  it.each([
    ['not synced', { row: null, language: 'es', malformed: false }, 'template_not_found'],
    ['pending', { ...APPROVED, row: { ...APPROVED.row, status: 'PENDING' } }, 'template_not_approved'],
    ['marketing', { ...APPROVED, row: { ...APPROVED.row, category: 'Marketing' } }, 'template_category'],
    ['no image header', { ...APPROVED, row: { ...APPROVED.row, header_type: null } }, 'template_header_unsupported'],
  ])('never sends with a template that is %s', async (_name, resolved, code) => {
    template.mockResolvedValue(resolved)
    const f = fakeAdmin()
    const send = sendOk()
    expect(await sendPackagingNotice(ctx, f.admin, ORDER, 'k', { sendMessage: send })).toMatchObject({ error: code })
    expect(send).not.toHaveBeenCalled()
    expect(f.calls.some(([n]) => n === 'begin_packaging_notice')).toBe(false)
  })
  it('does not send on a replay, a refusal or a failed last check', async () => {
    for (const rpc of [
      { begin_packaging_notice: { ok: true, replay: true, notice_id: 'n1' } },
      { begin_packaging_notice: { ok: false, reason: 'uncertain' } },
      { mark_packaging_notice_sending: { ok: false, reason: 'order_cancelled' } },
    ]) {
      const send = sendOk()
      await sendPackagingNotice(ctx, fakeAdmin(rpc).admin, ORDER, 'k', { sendMessage: send })
      expect(send).not.toHaveBeenCalled()
    }
  })
  it.each([
    ['Meta rejected it', new SendMessageError('meta_error', 'Meta API error: invalid', 502), 'failed'],
    ['the network dropped', new SendMessageError('meta_error', 'Meta API error: fetch failed', 502), 'uncertain'],
    ['it was not saved after Meta', new SendMessageError('db_error', 'Message sent to Meta but failed to save to DB', 500), 'uncertain'],
    ['an unknown error', new Error('boom'), 'uncertain'],
  ])('when %s the attempt is %s', async (_name, error, outcome) => {
    const f = fakeAdmin()
    await sendPackagingNotice(ctx, f.admin, ORDER, 'k', { sendMessage: vi.fn(async () => { throw error }) })
    expect(f.finished()).toEqual([expect.objectContaining({ p_outcome: outcome })])
  })
  it('refuses a caller without access to the conversation', async () => {
    access.mockRejectedValue(new ForbiddenError('no'))
    const f = fakeAdmin()
    const send = sendOk()
    expect(await sendPackagingNotice(ctx, f.admin, ORDER, 'k', { sendMessage: send })).toMatchObject({ status: 403 })
    expect(await getPackagingNotice(ctx, f.admin, ORDER)).toMatchObject({ body: { visible: false } })
    expect(send).not.toHaveBeenCalled()
  })
})

describe('what the screen shows', () => {
  it('is invisible outside the scope and when paused with no history', async () => {
    for (const state of [{ scope: 'before_cutoff', refusal: 'before_cutoff' }, { scope: null, refusal: 'feature_paused' }]) {
      expect(await getPackagingNotice(ctx, fakeAdmin({ packaging_notice_state: state }).admin, ORDER)).toMatchObject({ body: { visible: false } })
    }
  })
  it.each([
    ['sent', 'accepted', false],
    ['delivered', 'delivered', false],
    ['read', 'delivered', false],
    ['failed', 'not_delivered', true],
  ])('a message %s reads as %s', async (messageStatus, state, canSend) => {
    const f = fakeAdmin()
    f.rows.order_packaging_photos = { id: 'p1', storage_path: 'x', uploaded_by_name: 'L', created_at: new Date().toISOString() }
    f.rows.order_packaging_notices = [{ id: 'n1', attempt: 1, status: 'accepted', message_row_id: 'm1', resolution: null, actor_name: 'L', claimed_at: new Date().toISOString(), sending_at: null }]
    f.rows.messages = [{ id: 'm1', status: messageStatus }]
    expect(await getPackagingNotice(ctx, f.admin, ORDER)).toMatchObject({ body: { can_send: canSend, attempts: [{ state }] } })
  })
  it('a failure Meta reported before the message was saved is not shown as pending', async () => {
    const f = fakeAdmin()
    f.rows.order_packaging_notices = [{ id: 'n1', attempt: 1, status: 'accepted', message_row_id: 'm1', wamid: 'wamid.early', resolution: null, actor_name: 'L', claimed_at: new Date().toISOString(), sending_at: null }]
    f.rows.messages = [{ id: 'm1', status: 'sent' }]
    f.rows.order_packaging_delivery_failures = [{ wamid: 'wamid.early' }]
    f.rows.order_packaging_photos = { id: 'p1', storage_path: 'x', uploaded_by_name: 'L', created_at: new Date().toISOString() }
    expect(await getPackagingNotice(ctx, f.admin, ORDER)).toMatchObject({ body: { can_send: true, attempts: [{ state: 'not_delivered' }] } })
  })
  it('shows an interrupted send as uncertain', () => {
    const row = { status: 'sending', claimed_at: new Date(0).toISOString(), sending_at: new Date(0).toISOString() } as never
    expect(attemptState(row, null)).toBe('uncertain')
  })
})
