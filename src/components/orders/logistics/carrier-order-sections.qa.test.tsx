// @vitest-environment jsdom
import { beforeAll, afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen } from '@testing-library/react'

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
  it('shows a QA-only way to select manual carrier from a default Shalom order', async () => {
    render(<CarrierOrderSections orderId="11111111-1111-4111-8111-111111111111" />)
    expect(await screen.findByTestId('manual-selector')).toHaveTextContent('QA selector true')
    expect(screen.getByText('Legacy logistics')).toBeInTheDocument()
    expect(screen.getByText('Shalom tracking')).toBeInTheDocument()
    expect(screen.getByText('Payments preserved')).toBeInTheDocument()
    expect(screen.queryByText('Manual packaging')).not.toBeInTheDocument()
  })
})
