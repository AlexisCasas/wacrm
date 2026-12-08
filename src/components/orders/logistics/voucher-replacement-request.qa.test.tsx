// @vitest-environment jsdom
import type { ReactNode } from 'react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('sonner', () => ({
  toast: { success: vi.fn(), error: vi.fn(), warning: vi.fn(), message: vi.fn() },
}))
vi.mock('next-intl', () => ({
  useTranslations: () => (key: string) => key,
}))
// Keep the test focused on the authorization/activation logic. The real
// dialog primitives are covered by the application's separate browser QA.
vi.mock('@/components/ui/dialog', () => {
  const Content = ({ children }: { children: ReactNode }) => <>{children}</>
  return {
    Dialog: ({ open, children }: { open: boolean; children: ReactNode }) =>
      open ? <div role="dialog">{children}</div> : null,
    DialogContent: Content,
    DialogFooter: Content,
    DialogHeader: Content,
    DialogTitle: ({ children }: { children: ReactNode }) => <h2>{children}</h2>,
  }
})

import { toast } from 'sonner'
import { VoucherReplacementRequest } from './voucher-replacement-request'

const ORDER = '11111111-1111-4111-8111-111111111111'
const CANDIDATE = '22222222-2222-4222-8222-222222222222'
const path = '/api/orders/logistics/orders/' + ORDER + '/voucher-replacement'
const reviewedCandidate = {
  id: CANDIDATE, reason: 'customer_change', status: 'pending_review',
  original_filename: 'voucher-v2.pdf', created_at: '2026-12-08T12:00:00Z',
  row_version: 2, reviewed_guide_number: '12345678', reviewed_guide_code: 'ABC123',
  reviewed_destination: 'Arequipa', reviewed_at: '2026-12-08T12:01:00Z',
}
const preview = (over: Record<string, unknown> = {}) => ({
  eligible: true, requiresSupervisor: true, staging_enabled: false,
  review_enabled: true, withdraw_enabled: true, activation_enabled: false,
  destination_change_required: true, destination_authorized: false,
  destination_authorization_enabled: true, confirmed_destination: 'Lima',
  approved_notice_pending: false, logistics_version: 5, shipment_version: 2,
  candidates: [reviewedCandidate],
  ...over,
})

type Handler = (url: string, init?: RequestInit) => { status?: number; body: unknown }
const mockFetch = (handle: Handler) => {
  const f = vi.fn(async (url: string, init?: RequestInit) => {
    const result = handle(String(url), init)
    return new Response(JSON.stringify(result.body), { status: result.status ?? 200 })
  })
  vi.stubGlobal('fetch', f)
  return f
}
const posts = (f: ReturnType<typeof mockFetch>) => f.mock.calls
  .filter(([, init]) => init?.method === 'POST')
  .map(([url, init]) => ({ url: String(url), payload: JSON.parse(String(init?.body)) as Record<string, unknown> }))

beforeEach(() => {
  vi.spyOn(window, 'confirm').mockReturnValue(true)
})
afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
  vi.restoreAllMocks()
  vi.clearAllMocks()
})

describe('SHALOM-VR-05 · isolated UI authorization contract', () => {
  it('renders no replacement actions when the server preview switch is OFF', async () => {
    const f = mockFetch(() => ({ status: 404, body: { error: 'feature_disabled' } }))
    const { container } = render(<VoucherReplacementRequest orderId={ORDER} />)
    await waitFor(() => expect(f).toHaveBeenCalledTimes(1))
    expect(container.querySelector('section')).toBeNull()
    expect(posts(f)).toEqual([])
  })

  it('shows a blocked destination without ever offering unauthorized activation', async () => {
    const f = mockFetch(() => ({
      body: preview({ destination_authorization_enabled: false, activation_enabled: false }),
    }))
    render(<VoucherReplacementRequest orderId={ORDER} />)
    expect(await screen.findByText('destinationRequiresApproval')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'approveDestination' })).toBeNull()
    expect(screen.queryByRole('button', { name: 'activate' })).toBeNull()
    expect(posts(f)).toEqual([])
  })

  it('requires reason and explicit customer attestation; approval does not activate V2', async () => {
    let approved = false
    let activated = false
    const onChanged = vi.fn()
    const f = mockFetch((_url, init) => {
      if (init?.method === 'POST') {
        const body = JSON.parse(String(init.body)) as { action: string }
        if (body.action === 'authorize_destination') {
          approved = true
          return { body: {
            authorization_id: '33333333-3333-4333-8333-333333333333',
            changed: true, activated: false,
          } }
        }
        if (body.action === 'activate') {
          activated = true
          return { body: {
            activated: true, changed: true, document_id: CANDIDATE,
            destination_changed: true, notice_pending: true,
          } }
        }
        return { status: 400, body: { error: 'unexpected_action' } }
      }
      if (activated) return { body: preview({
        candidates: [{ ...reviewedCandidate, status: 'approved' }],
        destination_change_required: false, destination_authorization_enabled: false,
        activation_enabled: false, approved_notice_pending: true,
      }) }
      return { body: preview({
        destination_authorization_enabled: !approved,
        destination_authorized: approved,
        activation_enabled: approved,
      }) }
    })
    render(<VoucherReplacementRequest orderId={ORDER} onChanged={onChanged} />)
    fireEvent.click(await screen.findByRole('button', { name: 'approveDestination' }))
    const dialog = screen.getByRole('dialog')
    const save = within(dialog).getByRole('button', { name: 'saveDestinationApproval' }) as HTMLButtonElement
    expect(save.disabled).toBe(true)
    fireEvent.change(within(dialog).getByRole('textbox'), {
      target: { value: 'Cliente solicita cambio de ciudad al nuevo voucher' },
    })
    expect(save.disabled).toBe(true)
    fireEvent.click(within(dialog).getByRole('checkbox'))
    expect(save.disabled).toBe(false)
    fireEvent.click(save)

    await waitFor(() => expect(posts(f)).toHaveLength(1))
    expect(posts(f)[0]).toEqual({
      url: path + '/' + CANDIDATE,
      payload: {
        action: 'authorize_destination', candidate_version: 2,
        logistics_version: 5, shipment_version: 2,
        reason: 'Cliente solicita cambio de ciudad al nuevo voucher',
        customer_confirmed: true,
      },
    })
    // Approval is not an order edit, a voucher activation or a Meta send.
    expect(activated).toBe(false)
    expect(onChanged).not.toHaveBeenCalled()
    expect(await screen.findByRole('button', { name: 'activate' })).toBeTruthy()
    expect(posts(f)).toHaveLength(1)

    fireEvent.click(screen.getByRole('button', { name: 'activate' }))
    await waitFor(() => expect(posts(f)).toHaveLength(2))
    expect(posts(f)[1]).toEqual({
      url: path + '/' + CANDIDATE,
      payload: {
        action: 'activate', candidate_version: 2,
        logistics_version: 5, shipment_version: 2,
      },
    })
    await waitFor(() => expect(onChanged).toHaveBeenCalledTimes(1))
    expect(toast.success).toHaveBeenCalledWith('destinationUpdated')
    expect(toast.warning).toHaveBeenCalledWith('noticePending')
    expect(f.mock.calls.every(([url]) => String(url).startsWith(path))).toBe(true)
  })

  it('rejects stale authorization and does not continue to voucher activation', async () => {
    const f = mockFetch((_url, init) => init?.method === 'POST'
      ? { status: 409, body: { error: 'stale_guide' } }
      : { body: preview() })
    render(<VoucherReplacementRequest orderId={ORDER} />)
    fireEvent.click(await screen.findByRole('button', { name: 'approveDestination' }))
    const dialog = screen.getByRole('dialog')
    fireEvent.change(within(dialog).getByRole('textbox'), {
      target: { value: 'Nuevo destino de pedido confirmado por el cliente' },
    })
    fireEvent.click(within(dialog).getByRole('checkbox'))
    fireEvent.click(within(dialog).getByRole('button', { name: 'saveDestinationApproval' }))
    await waitFor(() => expect(toast.error).toHaveBeenCalled())
    expect(posts(f)).toHaveLength(1)
    expect(posts(f)[0].payload.action).toBe('authorize_destination')
    expect(screen.queryByRole('button', { name: 'activate' })).toBeNull()
  })
})
