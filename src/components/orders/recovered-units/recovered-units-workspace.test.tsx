// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

const h = vi.hoisted(() => ({ post: vi.fn(async (_url: string, _body: Record<string, unknown>) => ({ ok: true, body: {} })) }))
vi.mock('next-intl', () => {
  const t = (key: string, values?: Record<string, unknown>) => (values ? `${key} ${Object.values(values).join('/')}` : key)
  return { useTranslations: () => Object.assign(t, { has: () => false }), useLocale: () => 'es' }
})
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn() } }))
vi.mock('@/components/orders/logistics/api', () => {
  const piece = (line: number, item: number, quantity: number, product: string) => ({
    case_id: 'case-1', order_id: 'order-1', unit_id: null, row_version: 0, stage: 'returned', customer_name: 'Cliente', product,
    original_price: 30, unit_condition: null, product_matches: null, held_for: null, expires_at: null, proposal: null,
    blockers: ['not_verified'], line_number: line, item_index: item, line_quantity: quantity, line_count: 2, pending_units: 1,
  })
  return {
    api: async (url: string) => url.includes('/ledger')
      ? { ok: false, body: {} }
      : { ok: true, body: { items: [piece(1, 2, 2, 'Producto A'), piece(2, 1, 1, 'Producto B')], next: null, viewer_area: 'logistics' } },
    postJson: h.post,
    newRequestKey: () => 'request-key-0001',
  }
})

import { RecoveredUnitsWorkspace } from './recovered-units-workspace'

afterEach(cleanup)

describe('recovered products, piece by piece', () => {
  it('lists each product apart and verifies the piece that was opened', async () => {
    render(<RecoveredUnitsWorkspace />)
    await screen.findByText(/Producto A · pieceOf 2\/2/)
    // a line with a single piece carries no counter
    expect(screen.getByText(/Producto B/).textContent).not.toContain('pieceOf')

    fireEvent.click(screen.getAllByRole('button', { name: 'manage' })[0])
    // only the opened piece shows its controls
    expect(screen.getAllByRole('button', { name: 'verify' })).toHaveLength(1)
    fireEvent.change(screen.getByLabelText(/field\.reason/), { target: { value: 'revisado' } })
    fireEvent.change(screen.getByLabelText(/field\.matches/), { target: { value: 'yes' } })
    fireEvent.change(screen.getByLabelText(/field\.condition/), { target: { value: 'intact' } })
    fireEvent.click(screen.getByRole('button', { name: 'verify' }))

    await waitFor(() => expect(h.post).toHaveBeenCalledTimes(1))
    expect(h.post.mock.calls[0][1]).toMatchObject({ action: 'verify', case_id: 'case-1', line_number: 1, item_index: 2 })
  })
})
