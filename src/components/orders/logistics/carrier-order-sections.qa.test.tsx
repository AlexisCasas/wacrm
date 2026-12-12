// @vitest-environment jsdom
import { beforeAll, afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'

import { api, LOGISTICS_CHANGED_EVENT } from '@/components/orders/logistics/api'

vi.mock('@/components/orders/logistics/api', () => ({
  api: vi.fn().mockResolvedValue({
    ok: true, status: 200,
    body: { tracking_mode: 'shalom', manual_agency_name: null },
  }),
  LOGISTICS_CHANGED_EVENT: 'wacrm:logistics-changed',
}))
vi.mock('@/components/orders/logistics/logistics-panel', () => ({
  LogisticsPanel: () => <div>Legacy logistics</div>,
}))
vi.mock('@/components/orders/shalom/shalom-section', () => ({
  ShalomSection: () => <div>Shalom tracking</div>,
}))
vi.mock('@/components/orders/payments/payments-section', () => ({
  PaymentsSection: () => <div>Payments preserved</div>,
}))
vi.mock('@/components/orders/logistics/manual-tracking-selector', () => ({
  ManualTrackingSelector: ({ allowWrite }: { allowWrite?: boolean }) =>
    <div data-testid="manual-selector">QA selector {String(allowWrite)}</div>,
}))
vi.mock('@/components/orders/logistics/manual-carrier-documents-preview', () => ({
  ManualCarrierDocumentsPreview: () => <div>Manual documents</div>,
}))
vi.mock('@/components/orders/logistics/manual-packaging-qa', () => ({
  ManualPackagingQa: () => <div>Manual packaging</div>,
}))
vi.mock('@/components/orders/logistics/manual-status-qa', () => ({
  ManualStatusQa: () => <div>Manual status</div>,
}))

let CarrierOrderSections: typeof import('./carrier-order-sections').CarrierOrderSections
beforeAll(async () => {
  vi.stubEnv('NEXT_PUBLIC_WACRM_MANUAL_CARRIER_UI_PREVIEW', 'true')
  vi.stubEnv('NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_SELECTOR', 'true')
  ;({ CarrierOrderSections } = await import('./carrier-order-sections'))
})
afterEach(cleanup)

describe('Olva manual selector entrypoint (synthetic, no network)', () => {
  it('keeps legacy Shalom sections without duplicating the selector', async () => {
    render(<CarrierOrderSections orderId="11111111-1111-4111-8111-111111111111" />)
    expect(await screen.findByText('Legacy logistics')).toBeInTheDocument()
    expect(screen.queryByTestId('manual-selector')).not.toBeInTheDocument()
    expect(screen.getByText('Shalom tracking')).toBeInTheDocument()
    expect(screen.getByText('Payments preserved')).toBeInTheDocument()
    expect(screen.queryByText('Manual packaging')).not.toBeInTheDocument()
  })
  it('mounts the QA-only selector exclusively inside Envío in Confirmados drawer', () => {
    const source = readFileSync(resolve(process.cwd(), 'src/components/orders/confirmed-orders-workspace.tsx'), 'utf8')
    const shippingTitle = '<SectionTitle icon={Truck}>{' + 't(' + '"shipping"' + ')}</SectionTitle>'
    const shipping = source.slice(source.indexOf(shippingTitle))
    const selector = shipping.indexOf('<ManualTrackingSelector key={order.id} orderId={order.id} allowWrite=')
    const endOfShipping = shipping.indexOf('</section>')
    expect(selector).toBeGreaterThan(0)
    expect(selector).toBeLessThan(endOfShipping)
    expect(source).toContain('<ManualPendingPreview')
    expect(source).toContain('process.env.NEXT_PUBLIC_WACRM_MANUAL_CARRIER_QA_SELECTOR === "true"')
  })

  it('switches from Shalom to manual without displaying both sets of controls', async () => {
    const mock = vi.mocked(api)
    mock.mockResolvedValueOnce({ ok: true, status: 200, body: { tracking_mode: 'shalom', manual_agency_name: null } } as never)
    render(<CarrierOrderSections orderId="11111111-1111-4111-8111-111111111111" />)
    expect(await screen.findByText('Shalom tracking')).toBeInTheDocument()
    mock.mockResolvedValueOnce({ ok: true, status: 200, body: { tracking_mode: 'manual', manual_agency_name: 'Olva' } } as never)
    window.dispatchEvent(new CustomEvent(LOGISTICS_CHANGED_EVENT, { detail: { orderId: '11111111-1111-4111-8111-111111111111' } }))
    expect(await screen.findByText('Manual packaging')).toBeInTheDocument()
    expect(screen.queryByText('Shalom tracking')).not.toBeInTheDocument()
    expect(screen.getByText('Payments preserved')).toBeInTheDocument()
  })
  it('blocks logistics if the mode cannot be verified and preserves payments', async () => {
    vi.mocked(api).mockResolvedValueOnce({ ok: false, status: 503, body: { error: 'unavailable' } })
    render(<CarrierOrderSections orderId="11111111-1111-4111-8111-111111111111" />)
    await waitFor(() => expect(screen.getByRole('alert')).toHaveTextContent('Acciones logísticas bloqueadas'))
    expect(screen.queryByText('Shalom tracking')).not.toBeInTheDocument()
    expect(screen.getByText('Payments preserved')).toBeInTheDocument()
  })

})
