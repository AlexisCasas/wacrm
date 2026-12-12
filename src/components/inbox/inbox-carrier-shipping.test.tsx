// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'

const h = vi.hoisted(() => ({
  response: { ok: true, status: 200, body: { tracking_mode: 'shalom', manual_agency_name: null } } as {
    ok: boolean; status: number; body: { tracking_mode: string; manual_agency_name: string | null }
  },
}))
vi.mock('@/components/orders/logistics/api', () => ({
  api: vi.fn(async () => h.response),
  LOGISTICS_CHANGED_EVENT: 'wacrm:logistics-changed',
}))
vi.mock('@/components/orders/shalom/shalom-section', () => ({
  ShalomSection: () => <div data-testid="shalom">Guía de Shalom</div>,
}))
vi.mock('@/components/orders/logistics/manual-carrier-documents-preview', () => ({
  ManualCarrierDocumentsPreview: () => <div data-testid="manual-docs">Boleta</div>,
}))
vi.mock('@/components/orders/logistics/manual-packaging-qa', () => ({
  ManualPackagingQa: () => <div data-testid="manual-packing">Embalaje manual</div>,
}))
vi.mock('@/components/orders/logistics/manual-status-qa', () => ({
  ManualStatusQa: () => <div data-testid="manual-status">Estado manual</div>,
}))
const orderId = '11111111-1111-4111-8111-111111111111'

afterEach(() => {
  cleanup()
  vi.unstubAllEnvs()
  vi.resetModules()
})

describe('Logistics Inbox carrier display', () => {
  it('preserves Shalom as default and unchanged when preview is disabled', async () => {
    vi.stubEnv('NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW', 'false')
    const { InboxCarrierShipping } = await import('./inbox-carrier-shipping')
    render(<InboxCarrierShipping orderId={orderId} />)
    expect(screen.getByText('Envío · Shalom')).toBeInTheDocument()
    expect(screen.getByTestId('shalom')).toBeInTheDocument()
    expect(screen.queryByTestId('manual-docs')).not.toBeInTheDocument()
  })

  it('shows the saved manual agency, never the Shalom module', async () => {
    vi.stubEnv('NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW', 'true')
    h.response = { ok: true, status: 200, body: { tracking_mode: 'manual', manual_agency_name: 'Olva' } }
    const { InboxCarrierShipping } = await import('./inbox-carrier-shipping')
    render(<InboxCarrierShipping orderId={orderId} />)
    expect(await screen.findByText('Envío · Olva')).toBeInTheDocument()
    expect(screen.getByTestId('manual-docs')).toBeInTheDocument()
    expect(screen.queryByTestId('shalom')).not.toBeInTheDocument()
  })

  it('fails closed when tracking mode cannot be verified', async () => {
    vi.stubEnv('NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW', 'true')
    h.response = { ok: false, status: 503, body: { tracking_mode: 'shalom', manual_agency_name: null } }
    const { InboxCarrierShipping } = await import('./inbox-carrier-shipping')
    render(<InboxCarrierShipping orderId={orderId} />)
    await waitFor(() => expect(screen.getByText('No se pudo verificar la agencia. Seguimiento bloqueado.')).toBeInTheDocument())
    expect(screen.queryByTestId('shalom')).not.toBeInTheDocument()
    expect(screen.queryByTestId('manual-docs')).not.toBeInTheDocument()
  })
})
