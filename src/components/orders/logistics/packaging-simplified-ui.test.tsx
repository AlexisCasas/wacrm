// @vitest-environment jsdom
// SHALOM-PACK-SKIP-01 · the logistics panel of the NEW eligible Shalom orders shows three steps and no packaging section; every other order keeps
// the previous four steps and the packaging controls exactly.
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'

vi.mock('next/navigation', () => ({ useRouter: () => ({ push: vi.fn() }) }))
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), message: vi.fn() } }))
vi.mock('next-intl', () => {
  const t = Object.assign((key: string, params?: Record<string, unknown>) => (params ? `${key}:${JSON.stringify(params)}` : key), { has: () => true })
  return { useLocale: () => 'es', useTranslations: () => t }
})

import { LogisticsPanel } from './logistics-panel'

const ORDER = '11111111-1111-4111-8111-111111111111'
const voucher = {
  id: '33333333-3333-4333-8333-333333333333', order_id: ORDER, kind: 'voucher', status: 'validated', association: 'direct', version: 1, row_version: 1, batch_id: null,
  original_filename: 'voucher.pdf', mime_type: 'application/pdf', size_bytes: 10, ocr_status: 'none', ocr_attempts: 0, ocr_error_code: null, validated_at: '2026-12-06T10:00:00Z', created_at: '2026-12-06T10:00:00Z',
}
const panel = (status: string, extra: Record<string, unknown> = {}, logistics: Record<string, unknown> = {}) => ({
  order: {},
  logistics: { status, version: 1, voucher_document_id: voucher.id, evidence_document_id: null, packaging_mode: 'standard', ...logistics },
  vouchers: status === 'pending_voucher' ? [] : [voucher],
  evidence: null,
  dispatches: [],
  customer_dispatches: [],
  events: [],
  ...extra,
})
const serve = (body: unknown) => vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify(body), { status: 200 })))

beforeEach(() => {})
afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

describe('SHALOM-PACK-SKIP-01 · logistics panel', () => {
  it('new eligible order, voucher validated: three steps, no packaging step, no packaging section, voucher send still there', async () => {
    serve(panel('voucher_validated', { packaging_simplified: true }, { packaging_mode: 'voucher_direct' }))
    render(<LogisticsPanel orderId={ORDER} />)
    expect(await screen.findByText('status.voucher_validated')).toBeTruthy()
    expect(screen.getByText('status.pending_voucher')).toBeTruthy()
    expect(screen.getByText('status.ready_for_dispatch')).toBeTruthy()
    expect(screen.queryByText('status.packing')).toBeNull()
    expect(screen.queryByText('packagingTitle')).toBeNull()
    expect(screen.queryByRole('button', { name: /startPackaging/ })).toBeNull()
    expect(screen.queryByRole('button', { name: /sendTemplate/ })).toBeNull()
    expect(screen.getByRole('button', { name: /customerSendVoucher/ })).toBeTruthy()
  })

  it('new eligible order already ready_for_dispatch: three steps, none pending', async () => {
    serve(panel('ready_for_dispatch', { packaging_simplified: true }, { packaging_mode: 'voucher_direct' }))
    const { container } = render(<LogisticsPanel orderId={ORDER} />)
    expect(await screen.findByText('status.ready_for_dispatch')).toBeTruthy()
    expect(screen.queryByText('status.packing')).toBeNull()
    expect(screen.queryByText('packagingTitle')).toBeNull()
    expect(container.querySelectorAll('ol li')).toHaveLength(3)
  })

  it('order created BEFORE the activation (standard, even with the account switch on): the four steps and the packaging controls stay', async () => {
    serve(panel('voucher_validated', { packaging_simplified: false }))
    const { container } = render(<LogisticsPanel orderId={ORDER} />)
    expect(await screen.findByText('status.packing')).toBeTruthy()
    expect(screen.getByRole('button', { name: /startPackaging/ })).toBeTruthy()
    expect(container.querySelectorAll('ol li')).toHaveLength(4)
  })

  it('old order in packing: previous UI intact, send disabled until evidence', async () => {
    serve(panel('packing'))
    render(<LogisticsPanel orderId={ORDER} />)
    expect(await screen.findByText('status.packing')).toBeTruthy()
    expect((screen.getByRole('button', { name: /sendTemplate/ }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('a payload without the new fields (previous API) keeps the previous UI', async () => {
    serve(panel('voucher_validated'))
    const { container } = render(<LogisticsPanel orderId={ORDER} />)
    await waitFor(() => expect(container.querySelectorAll('ol li')).toHaveLength(4))
  })

  it('direct order that was moved to packing through the API (or switch turned off): the previous UI is shown so nothing is hidden or stuck', async () => {
    serve(panel('packing', { packaging_simplified: true }, { packaging_mode: 'voucher_direct' }))
    const { container } = render(<LogisticsPanel orderId={ORDER} />)
    expect(await screen.findByText('status.packing')).toBeTruthy()
    expect(container.querySelectorAll('ol li')).toHaveLength(4)
    expect(screen.getByRole('button', { name: /sendTemplate/ })).toBeTruthy()
  })
})
