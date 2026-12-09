// @vitest-environment jsdom
import type { ReactNode } from 'react'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), message: vi.fn() } }))
vi.mock('next-intl', () => ({ useTranslations: () => (key: string) => key }))
vi.mock('@/components/ui/dialog', () => {
  const Content = ({ children }: { children: ReactNode }) => <>{children}</>
  return {
    Dialog: ({ open, children }: { open: boolean; children: ReactNode }) => (open ? <div role="dialog">{children}</div> : null),
    DialogContent: Content, DialogFooter: Content, DialogHeader: Content,
    DialogTitle: ({ children }: { children: ReactNode }) => <h2>{children}</h2>,
  }
})

import { toast } from 'sonner'
import { VoucherReplacementRequest } from './voucher-replacement-request'

// OCR in the "Revisar guía" screen of a V2/V3 candidate is a SUGGESTION: it fills the four fields, never saves the review, never authorizes a
// destination or a recipient and never activates the candidate.

const ORDER = '11111111-1111-4111-8111-111111111111'
const CANDIDATE = '22222222-2222-4222-8222-222222222222'
const path = `/api/orders/logistics/orders/${ORDER}/voucher-replacement`
const candidate = {
  id: CANDIDATE, reason: 'other', status: 'pending_review', original_filename: 'voucher-v2.jpg', created_at: '2026-12-09T04:19:00Z',
  row_version: 1, reviewed_guide_number: null, reviewed_guide_code: null, reviewed_destination: null, reviewed_at: null,
}
const preview = {
  eligible: true, requiresSupervisor: false, staging_enabled: true, review_enabled: true, withdraw_enabled: true, activation_enabled: false,
  destination_change_required: false, destination_authorized: false, destination_authorization_enabled: false, confirmed_destination: 'Lima',
  approved_notice_pending: false, logistics_version: 1, shipment_version: 0, candidates: [candidate],
}
const SUGGESTION = { fields: { number: '700123456', code: 'AB12', destination: 'AREQUIPA', dni: '12345678' } }

type Reply = { status?: number; body: unknown }
const setup = (ocr: () => Reply | Promise<Reply>) => {
  const fetchMock = vi.fn(async (url: string, init?: RequestInit) => {
    if (init?.method === 'POST') {
      if (String(url).endsWith('/ocr')) { const r = await ocr(); return new Response(JSON.stringify(r.body), { status: r.status ?? 200 }) }
      return new Response(JSON.stringify({ changed: true }), { status: 200 })
    }
    return new Response(JSON.stringify(preview), { status: 200 })
  })
  vi.stubGlobal('fetch', fetchMock)
  return fetchMock
}
const posts = (f: ReturnType<typeof setup>) => f.mock.calls.filter(([, i]) => i?.method === 'POST')
  .map(([url, init]) => ({ url: String(url), payload: JSON.parse(String(init?.body ?? '{}')) as Record<string, unknown> }))
const openReview = async () => {
  render(<VoucherReplacementRequest orderId={ORDER} />)
  fireEvent.click(await screen.findByRole('button', { name: 'review' }))
  await screen.findByRole('dialog')
}
const inputs = () => Array.from(document.querySelectorAll('input[type="text"]')) as HTMLInputElement[]
const values = () => inputs().map((i) => i.value)
const save = () => screen.getByRole('button', { name: 'saveReview' }) as HTMLButtonElement

afterEach(() => { cleanup(); vi.unstubAllGlobals(); vi.clearAllMocks() })

describe('SHALOM-VR OCR · «Leer nuevo voucher con OCR» in the review dialog', () => {
  it('offers the button and the hint, and calls nothing until the worker clicks', async () => {
    const f = setup(() => ({ body: SUGGESTION }))
    await openReview()
    expect(screen.getByRole('button', { name: 'readNewVoucherOcr' })).toBeTruthy()
    expect(screen.getByText('ocrReviewHint')).toBeTruthy()
    expect(values()).toEqual(['', '', '', ''])
    expect(save().disabled).toBe(true)
    expect(posts(f)).toEqual([])
  })

  it('click -> ONE request to /ocr with an empty body; the four fields are suggested; nothing is saved, authorized or activated', async () => {
    const f = setup(() => ({ body: SUGGESTION }))
    await openReview()
    fireEvent.click(screen.getByRole('button', { name: 'readNewVoucherOcr' }))
    await waitFor(() => expect(values()).toEqual(['700123456', 'AB12', 'AREQUIPA', '12345678']))
    expect(posts(f)).toEqual([{ url: `${path}/${CANDIDATE}/ocr`, payload: {} }])
    expect(toast.message).toHaveBeenCalledWith('ocrReviewHint')
    expect(toast.success).not.toHaveBeenCalled() // "review saved" was never shown
    // The suggestion only enables the Save button; saving is still the worker's click.
    expect(save().disabled).toBe(false)
  })

  it('the worker can correct a suggestion and only then save: exactly one review POST with the CORRECTED values, no activation', async () => {
    const f = setup(() => ({ body: SUGGESTION }))
    await openReview()
    fireEvent.click(screen.getByRole('button', { name: 'readNewVoucherOcr' }))
    await waitFor(() => expect(values()[0]).toBe('700123456'))
    fireEvent.change(inputs()[0], { target: { value: '700999888' } })
    fireEvent.change(inputs()[2], { target: { value: 'CUSCO' } })
    fireEvent.click(save())
    await waitFor(() => expect(toast.success).toHaveBeenCalledWith('reviewSaved'))
    const sent = posts(f)
    expect(sent.map((p) => [p.url, p.payload.action])).toEqual([
      [`${path}/${CANDIDATE}/ocr`, undefined],
      [`${path}/${CANDIDATE}`, 'review'],
    ])
    expect(sent[1].payload).toMatchObject({ number: '700999888', code: 'AB12', destination: 'CUSCO', dni: '12345678', expected_version: 1 })
    expect(sent.some((p) => ['activate', 'authorize_destination', 'authorize_recipient'].includes(String(p.payload.action)))).toBe(false)
  })

  it('never overwrites what the worker already typed: only empty fields are filled', async () => {
    setup(() => ({ body: SUGGESTION }))
    await openReview()
    fireEvent.change(inputs()[0], { target: { value: '700111222' } })
    fireEvent.change(inputs()[3], { target: { value: '87654321' } })
    fireEvent.click(screen.getByRole('button', { name: 'readNewVoucherOcr' }))
    await waitFor(() => expect(values()[1]).toBe('AB12'))
    expect(values()).toEqual(['700111222', 'AB12', 'AREQUIPA', '87654321'])
  })

  it.each([
    { name: 'provider not configured', status: 503, error: 'ocr_not_configured' },
    { name: 'provider error', status: 502, error: 'ocr_provider_error' },
    { name: 'timeout', status: 504, error: 'ocr_timeout' },
    { name: 'rate limited', status: 429, error: 'Rate limit exceeded' },
    { name: 'account switch off', status: 403, error: 'feature_disabled' },
  ])('$name -> warning, fields untouched, manual capture and saving still work', async ({ status, error }) => {
    const f = setup(() => ({ status, body: { error } }))
    await openReview()
    fireEvent.change(inputs()[0], { target: { value: '700111222' } })
    fireEvent.click(screen.getByRole('button', { name: 'readNewVoucherOcr' }))
    await waitFor(() => expect(toast.warning).toHaveBeenCalledWith('ocrUnavailable'))
    expect(values()).toEqual(['700111222', '', '', ''])
    fireEvent.change(inputs()[1], { target: { value: 'zz9' } })
    fireEvent.change(inputs()[2], { target: { value: 'Lima' } })
    fireEvent.change(inputs()[3], { target: { value: '12345678' } })
    expect(save().disabled).toBe(false)
    fireEvent.click(save())
    await waitFor(() => expect(posts(f).some((p) => p.payload.action === 'review')).toBe(true))
  })

  it('low confidence / incomplete answer (empty strings) fills nothing and the worker must type every field', async () => {
    setup(() => ({ body: { fields: { number: '', code: '', destination: '', dni: '12345678' } } }))
    await openReview()
    fireEvent.click(screen.getByRole('button', { name: 'readNewVoucherOcr' }))
    await waitFor(() => expect(values()[3]).toBe('12345678'))
    expect(values()).toEqual(['', '', '', '12345678'])
    expect(save().disabled).toBe(true)
  })

  it('while the OCR is reading, the button and Save are disabled, so a half-read form cannot be saved', async () => {
    let release: (reply: Reply) => void = () => undefined
    setup(() => new Promise<Reply>((resolve) => { release = resolve }))
    await openReview()
    fireEvent.change(inputs()[0], { target: { value: '700111222' } })
    fireEvent.change(inputs()[1], { target: { value: 'AB12' } })
    fireEvent.change(inputs()[2], { target: { value: 'Lima' } })
    fireEvent.change(inputs()[3], { target: { value: '12345678' } })
    expect(save().disabled).toBe(false)
    fireEvent.click(screen.getByRole('button', { name: 'readNewVoucherOcr' }))
    await waitFor(() => expect((screen.getByRole('button', { name: 'readNewVoucherOcr' }) as HTMLButtonElement).disabled).toBe(true))
    expect(save().disabled).toBe(true)
    release({ body: SUGGESTION })
    await waitFor(() => expect(save().disabled).toBe(false))
    expect(values()).toEqual(['700111222', 'AB12', 'Lima', '12345678'])
  })

  it('a second click while reading does not send a second request', async () => {
    let release: (reply: Reply) => void = () => undefined
    const f = setup(() => new Promise<Reply>((resolve) => { release = resolve }))
    await openReview()
    const button = screen.getByRole('button', { name: 'readNewVoucherOcr' })
    fireEvent.click(button)
    fireEvent.click(button)
    release({ body: SUGGESTION })
    await waitFor(() => expect(values()[0]).toBe('700123456'))
    expect(posts(f).filter((p) => p.url.endsWith('/ocr'))).toHaveLength(1)
  })
})
