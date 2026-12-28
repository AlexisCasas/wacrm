import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { buildSummaryTemplateParams, sendOrderCustomerTemplate } from './customer-templates'

vi.mock('@/lib/conversations/operational-access', () => ({ assertConversationOperationalAccess: vi.fn() }))
vi.mock('@/lib/orders/payments/balance', async (original) => ({
  ...(await original<typeof import('@/lib/orders/payments/balance')>()),
  resolveOrderBalance: vi.fn(async () => ({ available: true, total: 80, paid: 20, pending: 60 })),
}))

describe('buildSummaryTemplateParams', () => {
  it('keeps the approved 10-variable contract for the order summary', () => {
    expect(buildSummaryTemplateParams({
      customerName: 'Keyler Ortega',
      dni: '12345678',
      destination: 'Moquegua - Ilo - Ilo Puerto',
      items: [
        { quantity: 1, product_name: 'Guitarra Memphis' },
        { quantity: 1, product_name: 'Violin clásico' },
        { quantity: 1, product_name: 'capotraste' },
        { quantity: 1, product_name: 'afinador' },
      ],
      total: 580,
      paid: 80,
      pending: 500,
      shalomNumber: '123456',
      shalomCode: 'ABC123',
    })).toEqual([
      'Keyler Ortega',
      'Keyler Ortega',
      '12345678',
      'Moquegua - Ilo - Ilo Puerto',
      '1 × Guitarra Memphis · 1 × Violin clásico · 1 × capotraste · 1 × afinador',
      'S/ 580.00',
      'S/ 80.00',
      'S/ 500.00',
      '123456',
      'ABC123',
    ])
  })
})

describe('SHALOM-VR-06 stale manual voucher send guard', () => {
  it('returns a safe 409 with no Meta calls when SQL rejects an outdated voucher', async () => {
    const rpc = vi.fn().mockResolvedValue({ data: null, error: {
      code: '23514', message: 'stale_customer_voucher',
    } })
    const sendMessage = vi.fn()
    const admin = { rpc } as unknown as SupabaseClient
    const ctx = {
      accountId: '11111111-1111-4111-8111-111111111111',
      userId: '22222222-2222-4222-8222-222222222222',
      supabase: {} as SupabaseClient,
    }
    const result = await sendOrderCustomerTemplate(ctx, admin,
      '33333333-3333-4333-8333-333333333333', 'voucher',
      { sendMessage: sendMessage as never })
    expect(result).toEqual({ ok: false, status: 409, error: 'voucher_required' })
    expect(sendMessage).not.toHaveBeenCalled()
    expect(rpc).toHaveBeenCalledTimes(1)
  })
})

describe('template parameters with characters Meta rejects (#132018)', () => {
  const account = '11111111-1111-4111-8111-111111111111'
  const orderId = '33333333-3333-4333-8333-333333333333'

  function fakeAdmin(kind: 'summary' | 'voucher', customerName: string) {
    const rows: Record<string, unknown> = {
      message_templates: [{
        id: 't', account_id: account, user_id: 'u', name: 'tpl', language: 'es', status: 'APPROVED', category: 'Utility',
        header_type: kind === 'voucher' ? 'image' : null,
        body_text: Array.from({ length: kind === 'voucher' ? 3 : 10 }, (_, i) => `{{${i + 1}}}`).join(' '),
      }],
      order_confirmations: {
        id: orderId, customer_name: customerName, product: 'kit\r\nautomotriz', quantity: 1, price: 80,
        destination: 'Ancash, Huaraz', dni: '12345678',
      },
      order_confirmation_items: [],
      order_documents: {
        id: 'd', status: 'validated', kind: 'voucher', storage_path: 'a/b.jpg', mime_type: 'image/jpeg',
        reviewed_data: { shalom_number: '123456789', shalom_code: 'AB12' },
      },
    }
    const from = (table: string) => {
      const result = { data: rows[table], error: null }
      const q: Record<string, unknown> = {}
      q.select = q.eq = q.order = () => q
      q.maybeSingle = async () => result
      q.then = (resolve: (v: unknown) => unknown) => resolve(result)
      return q
    }
    const rpc = vi.fn(async (name: string) => ({
      error: null,
      data: name === 'begin_order_customer_template'
        ? { ok: true, dispatch_id: 'x', attempt: 2, conversation_id: 'c', voucher_document_id: 'd', template_name: 'tpl', template_language: 'es' }
        : { ok: true },
    }))
    const storage = { from: () => ({ createSignedUrl: async () => ({ data: { signedUrl: 'https://example.test/v.jpg' }, error: null }) }) }
    return { from, rpc, storage } as unknown as SupabaseClient
  }

  const cases = [
    { label: 'tabs', input: 'ERICKA EPIFANIA\tRURUSH\tSALVADOR', sent: 'ERICKA EPIFANIA RURUSH SALVADOR' },
    { label: 'line breaks', input: 'ERICKA\nEPIFANIA\r\nRURUSH', sent: 'ERICKA EPIFANIA RURUSH' },
    { label: 'repeated and unusual spaces', input: '  ERICKA     EPIFANIA \u00a0\u2028 RURUSH  ', sent: 'ERICKA EPIFANIA RURUSH' },
    { label: 'a normal value', input: 'ERICKA EPIFANIA RURUSH SALVADOR', sent: 'ERICKA EPIFANIA RURUSH SALVADOR' },
  ]
  const expected = {
    summary: (name: string) => [name, name, '12345678', 'Ancash, Huaraz', '1 × kit automotriz', 'S/ 80.00', 'S/ 20.00', 'S/ 60.00', '123456789', 'AB12'],
    voucher: (name: string) => [name, name, 'Ancash, Huaraz'],
  }

  describe.each(['summary', 'voucher'] as const)('%s', (kind) => {
    it.each(cases)('sends $label as clean text, with the same variables in the same order', async ({ input, sent }) => {
      const sendMessage = vi.fn().mockResolvedValue({ messageId: 'm', whatsappMessageId: 'w' })
      const admin = fakeAdmin(kind, input)
      const result = await sendOrderCustomerTemplate(
        { accountId: account, userId: '22222222-2222-4222-8222-222222222222', supabase: {} as SupabaseClient },
        admin, orderId, kind, { sendMessage: sendMessage as never },
      )
      expect(result.ok).toBe(true)
      expect(sendMessage).toHaveBeenCalledTimes(1)
      const payload = sendMessage.mock.calls[0][2]
      expect(payload.templateParams).toEqual(expected[kind](sent))
      expect(payload.templateMessageParams.body).toEqual(payload.templateParams)
      // Only the claim, the "sending" mark and the result are written: nothing else is touched.
      expect(vi.mocked(admin.rpc).mock.calls.map((c) => c[0])).toEqual([
        'begin_order_customer_template', 'mark_order_customer_template_sending', 'finish_order_customer_template',
      ])
    })
  })
})
