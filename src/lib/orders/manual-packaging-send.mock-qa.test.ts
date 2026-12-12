import { beforeEach, describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'

// No network, database or Meta service is loaded by this isolated suite.
vi.mock('@/lib/orders/manual-packaging-template', () => ({
  prepareManualPackagingTemplate: vi.fn(),
}))
vi.mock('@/lib/conversations/operational-access', () => ({
  assertConversationOperationalAccess: vi.fn().mockResolvedValue(undefined),
}))
vi.mock('@/lib/whatsapp/send-message', () => ({
  SendMessageError: class extends Error {
    code = 'meta_error'
  },
  sendMessageToConversation: vi.fn(() => {
    throw new Error('REAL_WHATSAPP_CALL_PROHIBITED')
  }),
}))
import { prepareManualPackagingTemplate } from '@/lib/orders/manual-packaging-template'
import { assertConversationOperationalAccess } from '@/lib/conversations/operational-access'
import { sendMessageToConversation } from '@/lib/whatsapp/send-message'
import { noManualHeaderDocumentSource } from './manual-packaging-header'
import { sendManualPackagingTemplate } from './manual-packaging-send'

const accountId = '11111111-1111-4111-8111-111111111111'
const userId = '22222222-2222-4222-8222-222222222222'
const orderId = '33333333-3333-4333-8333-333333333333'
const dispatchId = '44444444-4444-4444-8444-444444444444'
const conversationId = '55555555-5555-4555-8555-555555555555'
const key = 'qa-olva-template-001'

type DbResult = { data: unknown; error: unknown }
const ok = (data: unknown): DbResult => ({ data, error: null })
const prepared = (headerType: string | null = null) => ({
  ok: true, status: 200,
  body: { headerType, orderId, conversationId, name: 'embalaje_general',
    language: 'es', params: ['Cliente QA'] },
})

function setup(prior: unknown = null) {
  const maybeSingle = vi.fn().mockResolvedValue(ok(prior))
  const query = {
    select: vi.fn(), eq: vi.fn(), maybeSingle,
  }
  query.select.mockReturnValue(query)
  query.eq.mockReturnValue(query)
  const from = vi.fn().mockReturnValue(query)
  const rpc = vi.fn()
  const client = { from } as unknown as SupabaseClient
  const admin = { rpc } as unknown as SupabaseClient
  const ctx = { accountId, userId, role: 'agent', supabase: client } as unknown as LogisticsCaller
  const send = vi.fn()
  vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared() as never)
  return { ctx, admin, rpc, send, from, maybeSingle }
}

beforeEach(() => {
  vi.clearAllMocks()
})

describe('Olva packaging template: mocked transport, no real WhatsApp', () => {
  it('replays a completed dispatch without preparation, RPC or second message', async () => {
    const a = setup({ id: dispatchId, status: 'sent', request_key: key })
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(result).toEqual({
      ok: true, status: 200,
      body: { dispatch_id: dispatchId, status: 'sent', order_status: 'processed', replay: true },
    })
    expect(prepareManualPackagingTemplate).not.toHaveBeenCalled()
    expect(a.rpc).not.toHaveBeenCalled()
    expect(a.send).not.toHaveBeenCalled()
  })

  it.each(['claimed', 'sending', 'uncertain'])(
    'blocks an open %s dispatch without a second send', async (status) => {
      const a = setup({ id: dispatchId, status, request_key: key })
      const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
      expect(result).toMatchObject({ ok: false, status: 409, error: 'dispatch_open' })
      expect(a.send).not.toHaveBeenCalled()
      expect(a.rpc).not.toHaveBeenCalled()
    },
  )

  const evId = '66666666-6666-4666-8666-666666666666'
  const docPath = `account-${accountId}/orders/${orderId}/evidence/pack.jpg`
  const doc = (over: Record<string, unknown> = {}) => ({
    account_id: accountId, order_id: orderId, storage_bucket: 'order-docs',
    storage_path: docPath, mime_type: 'image/jpeg', ...over,
  })
  function withStorage(a: ReturnType<typeof setup>, signed: unknown = { signedUrl: 'https://signed.example/qa' }, error: unknown = null) {
    const createSignedUrl = vi.fn().mockResolvedValue({ data: signed, error })
    ;(a.admin as unknown as { storage: unknown }).storage = { from: vi.fn(() => ({ createSignedUrl })) }
    return createSignedUrl
  }

  it('refuses video headers before claiming or sending', async () => {
    const a = setup()
    vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared('video') as never)
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(result).toMatchObject({ ok: false, status: 409, error: 'template_header_unsupported' })
    expect(a.rpc).not.toHaveBeenCalled()
    expect(a.send).not.toHaveBeenCalled()
  })

  it.each([
    ['empty evidence source (fail closed)', noManualHeaderDocumentSource, 'image', 'manual_header_evidence_required'],
    ['evidence missing', async () => null, 'image', 'manual_header_evidence_required'],
    ['document of another account', async () => doc({ account_id: '99999999-9999-4999-8999-999999999999' }), 'image', 'manual_header_evidence_required'],
    ['document of another order', async () => doc({ order_id: '99999999-9999-4999-8999-999999999999' }), 'image', 'manual_header_evidence_required'],
    ['path outside the order folder', async () => doc({ storage_path: 'account-x/orders/y/a.jpg' }), 'image', 'manual_header_evidence_required'],
    ['wrong bucket', async () => doc({ storage_bucket: 'other' }), 'image', 'manual_header_evidence_required'],
    ['pdf for an image header', async () => doc({ mime_type: 'application/pdf' }), 'image', 'manual_header_type_mismatch'],
    ['webp for an image header', async () => doc({ mime_type: 'image/webp' }), 'image', 'manual_header_type_mismatch'],
    ['image for a document header', async () => doc(), 'document', 'manual_header_type_mismatch'],
  ])('%s: controlled error, no claim, no send', async (_n, source, header, code) => {
    const a = setup()
    const sign = withStorage(a)
    vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared(header) as never)
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send, source as never, evId)
    expect(result).toMatchObject({ ok: false, status: 409, error: code })
    expect(JSON.stringify(result)).not.toContain('account-')
    expect(a.rpc).not.toHaveBeenCalled()
    expect(a.send).not.toHaveBeenCalled()
    expect(sign).not.toHaveBeenCalled()
  })

  it('refuses a media header when no exact photo id is supplied (never "latest")', async () => {
    const a = setup()
    withStorage(a)
    vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared('image') as never)
    const source = vi.fn(async () => doc())
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send, source as never)
    expect(result).toMatchObject({ ok: false, status: 409, error: 'manual_header_evidence_selection_required' })
    expect(source).not.toHaveBeenCalled()
    expect(a.rpc).not.toHaveBeenCalled()
    expect(a.send).not.toHaveBeenCalled()
  })

  it('passes the selected photo id to the source', async () => {
    const a = setup()
    withStorage(a)
    vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared('image') as never)
    const source = vi.fn(async () => null)
    await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send, source as never, evId)
    expect(source).toHaveBeenCalledWith(a.admin, accountId, orderId, evId)
  })

  it('signed URL failure is controlled, with no claim and no send', async () => {
    const a = setup()
    withStorage(a, null, { message: 'boom' })
    vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared('image') as never)
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send, async () => doc(), evId)
    expect(result).toMatchObject({ ok: false, status: 502, error: 'manual_header_storage_failed' })
    expect(a.rpc).not.toHaveBeenCalled()
    expect(a.send).not.toHaveBeenCalled()
  })

  it.each([['image', 'image/jpeg'], ['image', 'image/png'], ['document', 'application/pdf']])(
    'sends one mocked %s-header template with a temporary signed URL (%s)', async (header, mime) => {
      const a = setup()
      const sign = withStorage(a)
      vi.mocked(prepareManualPackagingTemplate).mockResolvedValue(prepared(header) as never)
      a.rpc
        .mockResolvedValueOnce(ok({ ok: true, dispatch_id: dispatchId, replay: false }))
        .mockResolvedValueOnce(ok({ ok: true }))
        .mockResolvedValueOnce(ok({ ok: true }))
      a.send.mockResolvedValue({ whatsappMessageId: 'wamid.qa.fake', messageId: 'msg-qa' })
      const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send, async () => doc({ mime_type: mime }), evId)
      expect(result).toMatchObject({ ok: true, body: { status: 'sent', order_status: 'processed' } })
      expect(sign).toHaveBeenCalledWith(docPath, 600)
      expect(a.send).toHaveBeenCalledTimes(1)
      expect(a.send.mock.calls[0]?.[2]).toMatchObject({
        templateMessageParams: { body: ['Cliente QA'], headerMediaUrl: 'https://signed.example/qa' },
      })
    },
  )

  it('text/no header sends without headerMediaUrl (existing behaviour)', async () => {
    const a = setup()
    a.rpc
      .mockResolvedValueOnce(ok({ ok: true, dispatch_id: dispatchId, replay: false }))
      .mockResolvedValueOnce(ok({ ok: true }))
      .mockResolvedValueOnce(ok({ ok: true }))
    a.send.mockResolvedValue({ whatsappMessageId: 'wamid.qa.fake', messageId: 'msg-qa' })
    await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(a.send.mock.calls[0]?.[2].templateMessageParams).toEqual({ body: ['Cliente QA'] })
  })

  it('confirms one mocked message, then records sent and processed', async () => {
    const a = setup()
    a.rpc
      .mockResolvedValueOnce(ok({ ok: true, dispatch_id: dispatchId, replay: false }))
      .mockResolvedValueOnce(ok({ ok: true }))
      .mockResolvedValueOnce(ok({ ok: true }))
    a.send.mockResolvedValue({ whatsappMessageId: 'wamid.qa.fake', messageId: 'msg-qa' })
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(result).toMatchObject({
      ok: true, body: { dispatch_id: dispatchId, status: 'sent', order_status: 'processed' },
    })
    expect(a.send).toHaveBeenCalledTimes(1)
    expect(a.send).toHaveBeenCalledWith(a.ctx.supabase, accountId, expect.objectContaining({
      conversationId, messageType: 'template', markConversationRead: false,
    }))
    expect(a.rpc.mock.calls.map(([name]) => name)).toEqual([
      'claim_manual_packaging_dispatch',
      'mark_manual_packaging_dispatch_sending',
      'finish_manual_packaging_dispatch',
    ])
    expect(a.rpc.mock.calls[2]?.[1]).toMatchObject({
      p_outcome: 'sent', p_wamid: 'wamid.qa.fake', p_dispatch: dispatchId,
    })
    expect(assertConversationOperationalAccess).toHaveBeenCalledTimes(1)
  })

  it('fails closed if the exclusive sending claim cannot be marked', async () => {
    const a = setup()
    a.rpc
      .mockResolvedValueOnce(ok({ ok: true, dispatch_id: dispatchId }))
      .mockResolvedValueOnce(ok({ ok: false }))
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(result).toMatchObject({ ok: false, error: 'dispatch_mark_failed' })
    expect(a.send).not.toHaveBeenCalled()
    expect(a.rpc).toHaveBeenCalledTimes(2)
  })

  it('records uncertain after transport throws, never auto-retries', async () => {
    const a = setup()
    a.rpc
      .mockResolvedValueOnce(ok({ ok: true, dispatch_id: dispatchId }))
      .mockResolvedValueOnce(ok({ ok: true }))
      .mockResolvedValueOnce(ok({ ok: true }))
    a.send.mockRejectedValue(new Error('unknown provider outcome'))
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(result).toMatchObject({ ok: false, status: 409, error: 'send_uncertain' })
    expect(a.send).toHaveBeenCalledTimes(1)
    expect(a.rpc.mock.calls[2]?.[1]).toMatchObject({
      p_outcome: 'uncertain', p_dispatch: dispatchId, p_wamid: null,
    })
  })

  it('fails closed when the provider accepted but ledger confirmation fails', async () => {
    const a = setup()
    a.rpc
      .mockResolvedValueOnce(ok({ ok: true, dispatch_id: dispatchId }))
      .mockResolvedValueOnce(ok({ ok: true }))
      .mockResolvedValueOnce({ data: null, error: { code: 'qa_db_failure' } })
    a.send.mockResolvedValue({ whatsappMessageId: 'wamid.qa.fake', messageId: 'msg-qa' })
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(result).toMatchObject({ ok: false, status: 409, error: 'dispatch_record_uncertain' })
    expect(a.send).toHaveBeenCalledTimes(1)
  })

  it('does not access provider when request key is invalid', async () => {
    const a = setup()
    const result = await sendManualPackagingTemplate(a.ctx, a.admin, orderId, 'bad key!', a.send)
    expect(result).toMatchObject({ ok: false, status: 400, error: 'invalid_request_key' })
    expect(a.from).not.toHaveBeenCalled()
    expect(a.send).not.toHaveBeenCalled()
  })

  it('never falls back to the real WhatsApp sender in synthetic QA', async () => {
    const a = setup({ id: dispatchId, status: 'sent', request_key: key })
    await sendManualPackagingTemplate(a.ctx, a.admin, orderId, key, a.send)
    expect(sendMessageToConversation).not.toHaveBeenCalled()
  })
})
