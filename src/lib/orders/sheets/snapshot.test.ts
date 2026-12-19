import { describe, expect, it } from 'vitest'
import { HEADERS, projectOrder, type ItemInput, type OrderInput } from './layout'
import { soldAs, type SheetSnapshot } from './snapshot'

// Synthetic data only.
const sold: OrderInput = {
  id: 'o1', account_id: 'a1', confirmed_at: '2026-12-16T16:31:07.474884+00:00', customer_name: 'Cliente Sintetico', dni: null, phone: '51900000000',
  product: 'Guitarra QA', quantity: 1, price: 180, order_description: null, agency: 'Shalom', destination: 'Lima', seller_name: 'Vendedor', order_status: 'Pedido confirmado', department: null,
}
const edited = { ...sold, product: '1 x Guitarra QA, color rojo\n1 x correa', quantity: 2, price: 190, destination: 'Otro', delivery_status: 'acknowledged' }
const lines: ItemInput[] = [
  { line_number: 1, catalog_product_id: null, product_name: 'Guitarra QA, color rojo', quantity: 1, unit_price: 170, subtotal: 170 },
  { line_number: 2, catalog_product_id: null, product_name: 'correa', quantity: 1, unit_price: 20, subtotal: 20 },
]
const snapshot: SheetSnapshot = { order_id: 'o1', order_data: sold, items: [] }
const column = (p: ReturnType<typeof projectOrder>, name: string) => p.lines.map((l) => l.cells[HEADERS.indexOf(name)])

describe('sales snapshot', () => {
  it('projects the order as confirmed, whatever Logistics changed afterwards', () => {
    const s = soldAs(edited, lines, snapshot)
    const p = projectOrder(s.order, s.items, '')
    expect(p.lines).toHaveLength(1)
    expect(p).toMatchObject({ units: 1, totalCents: 18000 })
    expect(column(p, 'Producto')).toEqual(['Guitarra QA'])
    expect(column(p, 'Destino')).toEqual(['Lima'])
    expect(column(p, 'Tipo')).toEqual(['tradicional'])
    expect(p.lines[0].cells).toEqual(projectOrder(sold, [], '').lines[0].cells)
    expect(s.order.delivery_status).toBe('acknowledged') // operational state still comes from the live order
  })

  it('keeps the lines that existed at confirmation', () => {
    const s = soldAs(edited, [], { ...snapshot, order_data: { ...sold, price: 190, quantity: 2 }, items: lines })
    expect(projectOrder(s.order, s.items, '').lines).toHaveLength(2)
  })

  it('an order without snapshot behaves as before', () => {
    const s = soldAs(edited, lines, undefined)
    expect(s.order).toBe(edited)
    expect(projectOrder(s.order, s.items, '').lines).toHaveLength(2)
  })
})
