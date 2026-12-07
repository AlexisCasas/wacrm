// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { api, LOGISTICS_CHANGED_EVENT } from '@/components/orders/logistics/api'
import { ManualPendingPreview } from './manual-pending-preview'

vi.mock('@/components/orders/logistics/api', () => ({
  api: vi.fn(),
  LOGISTICS_CHANGED_EVENT: 'wacrm:logistics-changed',
}))
vi.mock('@/components/orders/logistics/carrier-order-sections', () => ({
  CarrierOrderSections: ({ orderId }: { orderId: string }) => <div>Detalle {orderId}</div>,
}))

const order = {
  id: '11111111-1111-4111-8111-111111111111',
  customer_name: 'Cliente de prueba',
  product_summary: 'Producto',
  confirmed_at: '2026-12-04T12:00:00Z',
  manual_agency_name: 'Olva',
  manual_tracking_status: 'processed',
}

afterEach(() => {
  cleanup()
  vi.clearAllMocks()
})

describe('pendientes de otras agencias', () => {
  it('loads only on demand and opens the selected order', async () => {
    vi.mocked(api).mockResolvedValue({ ok: true, status: 200, body: { orders: [order], next_cursor: null } } as never)
    render(<ManualPendingPreview />)
    expect(api).not.toHaveBeenCalled()
    fireEvent.click(screen.getByRole('button', { name: 'Ver pendientes' }))
    expect(await screen.findByText('Cliente de prueba')).toBeInTheDocument()
    expect(screen.getByText('Procesado')).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Gestionar' }))
    expect(screen.getByText(`Detalle ${order.id}`)).toBeInTheDocument()
    act(() => window.dispatchEvent(new CustomEvent(LOGISTICS_CHANGED_EVENT, { detail: { orderId: order.id } })))
    await waitFor(() => expect(api).toHaveBeenCalledTimes(2))
    expect(await screen.findByText('Cliente de prueba')).toBeInTheDocument()
    expect(vi.mocked(api).mock.calls.every(([url]) => String(url).startsWith('/api/orders/logistics/manual-pending?'))).toBe(true)
  })

  it('reports access errors without showing order data', async () => {
    vi.mocked(api).mockResolvedValue({ ok: false, status: 403, body: { error: 'forbidden' } } as never)
    render(<ManualPendingPreview />)
    fireEvent.click(screen.getByRole('button', { name: 'Ver pendientes' }))
    expect(await screen.findByRole('alert')).toHaveTextContent('No tienes autorización')
    expect(screen.queryByText('Cliente de prueba')).not.toBeInTheDocument()
  })

  it.each([
    [500, 'No se pudo consultar el seguimiento manual.'],
    [503, 'No se pudo consultar el seguimiento manual.'],
    [504, 'El servidor no respondió a tiempo'],
    [0, 'El servidor no respondió a tiempo'],
  ])('explains a %i failure and recovers with Reintentar', async (status, message) => {
    vi.mocked(api)
      .mockResolvedValueOnce({ ok: false, status, body: { error: 'x' } } as never)
      .mockResolvedValue({ ok: true, status: 200, body: { orders: [order], next_cursor: null } } as never)
    render(<ManualPendingPreview />)
    fireEvent.click(screen.getByRole('button', { name: 'Ver pendientes' }))
    expect(await screen.findByRole('alert')).toHaveTextContent(message)
    expect(api).toHaveBeenCalledTimes(1)
    fireEvent.click(screen.getByRole('button', { name: 'Reintentar' }))
    expect(await screen.findByText('Cliente de prueba')).toBeInTheDocument()
    expect(screen.queryByRole('alert')).not.toBeInTheDocument()
    expect(api).toHaveBeenCalledTimes(2)
  })
})
