import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'

import { buildSummaryTemplateParams, sendOrderCustomerTemplate } from './customer-templates'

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
