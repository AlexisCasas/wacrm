// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

const push = vi.fn()
vi.mock('next/navigation', () => ({ useRouter: () => ({ push }) }))
vi.mock('next-intl', () => ({
  useLocale: () => 'es',
  useTranslations: () => (key: string, params?: Record<string, unknown>) => (params ? `${key}:${JSON.stringify(params)}` : key),
}))

import { ConfirmedOrdersWorkspace } from './confirmed-orders-workspace'

async function chooseSelect(label: string, optionText: string) {
  const trigger = screen.getByLabelText(label)
  fireEvent.pointerDown(trigger)
  fireEvent.mouseDown(trigger)
  fireEvent.pointerUp(trigger)
  fireEvent.mouseUp(trigger)
  fireEvent.click(trigger)
  const option = await screen.findByText(optionText)
  fireEvent.pointerDown(option)
  fireEvent.mouseDown(option)
  fireEvent.pointerUp(option)
  fireEvent.mouseUp(option)
  fireEvent.click(option)
}

const CONV = '33333333-3333-4333-8333-333333333333'
const order = (over: Record<string, unknown> = {}) => ({
  id: '11111111-1111-4111-8111-111111111111',
  confirmed_at: '2026-11-16T17:12:59.474993+00:00',
  customer_name: 'Cliente Uno',
  seller_name: 'Angelo Jesus',
  order_status: 'Pedido confirmado',
  delivery_status: 'held',
  agency: 'Shalom',
  tracking: { mode: 'shalom' },
  destination: 'Lima',
  department: 'Lima',
  conversation_id: CONV,
  total: 120,
  quantity: 2,
  product_summary: 'Producto A',
  lines: [{ line_number: 1, product_name: 'Producto A', quantity: 2, unit_price: null, subtotal: 120 }],
  is_multiproduct: false,
  ...over,
})
const multi = (over: Record<string, unknown> = {}) =>
  order({
    id: '22222222-2222-4222-8222-222222222222',
    customer_name: 'Cliente Tres',
    product_summary: '2 × Producto C + 1 × Producto D',
    quantity: 3,
    total: 175,
    is_multiproduct: true,
    lines: [
      { line_number: 1, product_name: 'Producto C', quantity: 2, unit_price: 75, subtotal: 150 },
      { line_number: 2, product_name: 'Producto D', quantity: 1, unit_price: 25, subtotal: 25 },
    ],
    ...over,
  })
const answer = (body: unknown, status = 200) => {
  const f = vi.fn().mockImplementation(async () => new Response(JSON.stringify(body), { status }))
  vi.stubGlobal('fetch', f)
  return f
}
const viewButtons = () => screen.getAllByRole('button', { name: /openOrder/ })

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
  push.mockReset()
})

describe('ConfirmedOrdersWorkspace: list', () => {
  it('renders customer, date, product, total, destination, both badges and seller; never DNI or phone', async () => {
    answer({ orders: [order({ ui_status: 'confirmed' })], next_cursor: null })
    const { container } = render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(screen.getByText('16 nov 2026 · 12:12')).toBeTruthy() // America/Lima
    expect(screen.getByText('Producto A')).toBeTruthy()
    expect(screen.getByText('units:{"count":2}')).toBeTruthy()
    expect(screen.getAllByText('S/ 120.00').length).toBeGreaterThan(0)
    expect(screen.getByText('Lima', { selector: 'p' })).toBeTruthy()
    expect(screen.getByText('Shalom')).toBeTruthy()
    expect(screen.getByText('stateBadge.confirmed')).toBeTruthy()
    expect(screen.queryByText('Pedido confirmado')).toBeNull() // the fixed stored label is no longer shown
    expect(screen.getByText('delivery.held')).toBeTruthy()
    expect(screen.getByText('Angelo Jesus')).toBeTruthy()
    expect(container.textContent).not.toMatch(/dni|phone|tel[eé]fono/i)
  })

  it('manual Olva tracking: effective agency primary, commercial agency secondary; Shalom row unchanged; unknown shows no agency', async () => {
    answer({
      orders: [
        order({ id: 'a1111111-1111-4111-8111-111111111111', customer_name: 'Cliente Olva', tracking: { mode: 'manual', name: 'Olva' } }),
        order({ id: 'b2222222-2222-4222-8222-222222222222', customer_name: 'Cliente Shalom' }),
        order({ id: 'c3333333-3333-4333-8333-333333333333', customer_name: 'Cliente Incierto', tracking: null }),
      ],
      next_cursor: null,
    })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Olva')
    const cells = screen.getAllByTestId('order-agency')
    expect(cells[0].textContent).toContain('trackingAgency:{"agency":"Olva"}')
    expect(cells[0].textContent).toContain('commercialAgency:{"agency":"Shalom"}')
    expect(cells[1].textContent).toBe('Shalom')
    expect(cells[2].textContent).toBe('—')
  })

  it('a multi-product row shows "N products" and the product names, not a duplicated order', async () => {
    answer({ orders: [multi()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('multiproduct:{"count":2}')
    expect(screen.getByText('Producto C +')).toBeTruthy()
    expect(screen.getByText('Producto D')).toBeTruthy()
    expect(screen.getAllByText('Cliente Tres')).toHaveLength(1)
  })

  it('summary cards come from the loaded data (loaded, pending integration, amount); nothing is hardcoded', async () => {
    answer({
      orders: [order(), multi(), order({ id: '33333333-3333-4333-8333-333333333333', total: 85.5, delivery_status: 'acknowledged' })],
      next_cursor: null,
    })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('statOrders')
    const card = (label: string) => screen.getByText(label).closest('div')!.parentElement as HTMLElement
    expect(within(card('statOrders')).getByText('3')).toBeTruthy()
    expect(within(card('statPending')).getByText('2')).toBeTruthy() // the acknowledged one is not "por gestionar"
    expect(within(card('statAmount')).getByText('S/ 380.50')).toBeTruthy()
    expect(screen.queryByText('statPartial')).toBeNull()
  })

  it('"pending integration" counts only existing technical states that are not complete (unknown ones are not invented into it)', async () => {
    const ids = ['a', 'b', 'c', 'd', 'e', 'f', 'g', 'h'].map((c, i) => `${i}${i}${i}${i}${i}${i}${i}${i}-0000-4000-8000-00000000000${i}`)
    const statuses = ['held', 'pending', 'sending', 'sent', 'failed', 'dead', 'acknowledged', 'brand_new_state']
    answer({ orders: statuses.map((delivery_status, i) => order({ id: ids[i], delivery_status })), next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('statPending')
    const card = screen.getByText('statPending').closest('div')!.parentElement as HTMLElement
    expect(within(card).getByText('6')).toBeTruthy()
  })

  it('with more pages the cards never claim a global figure: "+" on the counts and a "loaded orders" note on the amount', async () => {
    answer({ orders: [order()], next_cursor: 'CUR' })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('statOrders')
    expect(screen.getAllByText('1+')).toHaveLength(2)
    expect(screen.getAllByText('statPartial')).toHaveLength(3) // every card says it only covers the loaded orders
  })

  it('an unknown delivery status falls back to the neutral "unknown" label', async () => {
    answer({ orders: [order({ delivery_status: 'brand_new_state' })], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('delivery.unknown')
  })

  it('feature off and missing operational role show a message instead of breaking', async () => {
    answer({ error: 'feature_disabled' }, 403)
    const first = render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('disabled')
    first.unmount()
    answer({ error: 'operational_role_required' }, 403)
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('forbidden')
  })

  it('"Load more" asks for the next page with the cursor and never repeats an order', async () => {
    const second = order({ id: '44444444-4444-4444-8444-444444444444', customer_name: 'Cliente Dos' })
    const pages = [{ orders: [order()], next_cursor: 'CUR1' }, { orders: [order(), second], next_cursor: null }]
    const f = vi.fn(async (url: string) => (/\/api\/orders\/(shalom|payments|non-pickup)\//.test(String(url)) ? new Response('{}', { status: 403 }) : new Response(JSON.stringify(pages.shift()))))
    vi.stubGlobal('fetch', f)
    render(<ConfirmedOrdersWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: 'loadMore' }))
    await screen.findByText('Cliente Dos')
    expect(f.mock.calls.map(([u]) => String(u)).filter((u) => u.includes('/api/orders/confirmed'))[1]).toContain('cursor=CUR1')
    expect(screen.getAllByText('Cliente Uno')).toHaveLength(1)
    await waitFor(() => expect(screen.queryByRole('button', { name: 'loadMore' })).toBeNull())
  })

  it('PR-05B: the "En abandono" chip appears only when the server grants the list, narrows the loaded orders (loading more pages to find them) and clears with the filters', async () => {
    const second = order({ id: '44444444-4444-4444-8444-444444444444', customer_name: 'Cliente Dos' })
    // answered by what is asked (the chip switches the default view to "all", which reads the first page again)
    const page = (url: string) => (url.includes('cursor=') ? { orders: [second], next_cursor: null } : { orders: [order()], next_cursor: 'CUR1' })
    const f = vi.fn(async (url: string) => (String(url).includes('/api/orders/payments/') ? new Response('{}', { status: 403 }) : String(url).includes('/api/orders/shalom/abandoned') ? new Response(JSON.stringify({ order_ids: [second.id] })) : new Response(JSON.stringify(page(String(url))))))
    vi.stubGlobal('fetch', f)
    render(<ConfirmedOrdersWorkspace />)
    const chip = await screen.findByRole('button', { name: /abandonedFilter/ })
    expect(chip.getAttribute('aria-pressed')).toBe('false')
    await screen.findByText('Cliente Uno')
    fireEvent.click(chip)
    await screen.findByText('Cliente Dos')
    await waitFor(() => expect(screen.queryByText('Cliente Uno')).toBeNull())
    expect(chip.getAttribute('aria-pressed')).toBe('true')
    // the next page is always asked with the same view as the first one (never the previous view's cursor)
    expect(f.mock.calls.map(([u]) => String(u)).filter((u) => u.includes('cursor=')).every((u) => !u.includes('state='))).toBe(true)
    fireEvent.click(screen.getByRole('button', { name: 'clearFilters' }))
    await screen.findByText('Cliente Uno')
    expect(chip.getAttribute('aria-pressed')).toBe('false')
  })

  it('the "Ofertar" chip appears only while there are orders to offer, and replaces the "En abandono" filter when picked', async () => {
    const first = order()
    const second = order({ id: 'o-offer', customer_name: 'Cliente Ofertar' })
    const f = vi.fn(async (url: string) =>
      String(url).includes('/api/orders/payments/') ? new Response('{}', { status: 403 })
        : String(url).includes('/api/orders/shalom/offer') ? new Response(JSON.stringify({ order_ids: [second.id] }))
          : String(url).includes('/api/orders/shalom/abandoned') ? new Response(JSON.stringify({ order_ids: [] }))
            : new Response(JSON.stringify({ orders: [first, second], next_cursor: null })))
    vi.stubGlobal('fetch', f)
    render(<ConfirmedOrdersWorkspace />)
    const offer = await screen.findByRole('button', { name: /offerFilter/ })
    const abandoned = await screen.findByRole('button', { name: /abandonedFilter/ })
    fireEvent.click(abandoned)
    fireEvent.click(offer)
    await waitFor(() => expect(offer.getAttribute('aria-pressed')).toBe('true'))
    expect(abandoned.getAttribute('aria-pressed')).toBe('false')
    await waitFor(() => expect(screen.queryByText(first.customer_name)).toBeNull())
    expect(screen.getAllByText('Cliente Ofertar').length).toBeGreaterThan(0)
  })

  it('PR-05B: without access to the abandoned list (Commercial, flag OFF…) there is NO chip and the list is untouched', async () => {
    const f = vi.fn(async (url: string) => (String(url).includes('/api/orders/shalom/abandoned') ? new Response('{}', { status: 403 }) : new Response(JSON.stringify({ orders: [order()], next_cursor: null }))))
    vi.stubGlobal('fetch', f)
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await waitFor(() => expect(f.mock.calls.some(([u]) => String(u).includes('/abandoned'))).toBe(true))
    expect(screen.queryByRole('button', { name: /abandonedFilter/ })).toBeNull()
  })

  it('"Clear filters" is disabled until a filter is used, then resets the search', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    const clear = screen.getByRole('button', { name: 'clearFilters' }) as HTMLButtonElement
    expect(clear.disabled).toBe(true)
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'ana' } })
    expect(clear.disabled).toBe(false)
    await waitFor(() => expect(f.mock.calls.some(([u]) => String(u).includes('q=ana'))).toBe(true))
    fireEvent.click(clear)
    expect((screen.getByLabelText('searchLabel') as HTMLInputElement).value).toBe('')
    expect(clear.disabled).toBe(true)
  })
})

describe('ConfirmedOrdersWorkspace: Cobranza financial filters, id search', () => {
  it.each([
    ['balance', 'financial.balance'],
    ['unpaid', 'financial.unpaid'],
    ['partially_paid', 'financial.partially_paid'],
    ['paid', 'financial.paid'],
  ])('sends financial=%s to the server', async (value, label) => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await chooseSelect('financialFilter', label)
    await waitFor(() => expect(f.mock.calls.some(([u]) => String(u).includes(`financial=${value}`))).toBe(true))
  })

  it('defaults to Todos and clearFilters removes the financial query', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(screen.getByText('financialAll')).toBeTruthy()
    await chooseSelect('financialFilter', 'financial.paid')
    await waitFor(() => expect(f.mock.calls.some(([u]) => String(u).includes('financial=paid'))).toBe(true))
    fireEvent.click(screen.getByRole('button', { name: 'clearFilters' }))
    await waitFor(() => expect(String(f.mock.calls[f.mock.calls.length - 1][0])).not.toContain('financial='))
  })

  it('payment changes refresh an active financial view', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await chooseSelect('financialFilter', 'financial.balance')
    await waitFor(() => expect(f.mock.calls.some(([u]) => String(u).includes('financial=balance'))).toBe(true))
    const before = f.mock.calls.length
    window.dispatchEvent(new CustomEvent('wacrm:payments-changed', { detail: { orderId: order().id } }))
    await waitFor(() => expect(f.mock.calls.length).toBeGreaterThan(before))
  })

  it('the search box sends a full UUID and an id prefix as q, unchanged, and "Clear filters" resets it', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    const box = screen.getByLabelText('searchLabel') as HTMLInputElement
    fireEvent.change(box, { target: { value: 'b5479c55-78d8-4507-8ba5-d9c9923d9199' } })
    await waitFor(() => expect(f.mock.calls.some(([u]) => String(u).includes('q=b5479c55-78d8-4507-8ba5-d9c9923d9199'))).toBe(true))
    fireEvent.change(box, { target: { value: 'b5479c55' } })
    await waitFor(() => expect(f.mock.calls.some(([u]) => /q=b5479c55(&|$)/.test(String(u)))).toBe(true))
    fireEvent.click(screen.getByRole('button', { name: 'clearFilters' }))
    expect(box.value).toBe('')
    await waitFor(() => expect(String(f.mock.calls[f.mock.calls.length - 1][0])).not.toContain('q='))
  })
})

describe('ConfirmedOrdersWorkspace: Estado (logistics + Shalom) filter', () => {
  const calls = (f: ReturnType<typeof answer>) => f.mock.calls.map(([u]) => String(u))
  const last = (f: ReturnType<typeof answer>) => calls(f)[calls(f).length - 1]

  it.each([
    ['confirmed', 'state.confirmed'],
    ['processed', 'state.processed'],
    ['in_transit', 'state.in_transit'],
    ['at_destination', 'state.at_destination'],
    ['not_found', 'state.not_found'],
    ['finalized', 'state.finalized'],
  ])('sends state=%s to the server (before paginating)', async (value, label) => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await chooseSelect('stateFilter', label)
    await waitFor(() => expect(calls(f).some((u) => u.includes(`state=${value}`))).toBe(true))
  })

  it('starts on Confirmados, is independent of the Cobranza filter, and they combine', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(calls(f).filter((u) => u.startsWith('/api/orders/confirmed?'))[0]).toContain('state=confirmed')
    await chooseSelect('stateFilter', 'state.at_destination')
    await waitFor(() => expect(last(f)).toContain('state=at_destination'))
    expect(last(f)).not.toContain('financial=')
    await chooseSelect('financialFilter', 'financial.balance')
    await waitFor(() => expect(last(f)).toMatch(/financial=balance/))
    expect(last(f)).toContain('state=at_destination')
  })

  it('Estado + search keep both in the same request', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await chooseSelect('stateFilter', 'state.processed')
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'maria' } })
    await waitFor(() => expect(last(f)).toContain('q=maria'))
    expect(last(f)).toContain('state=processed')
  })

  it('"Load more" keeps the state filter and uses the cursor', async () => {
    const f = answer({ orders: [order()], next_cursor: 'CUR1' })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await chooseSelect('stateFilter', 'state.in_transit')
    await waitFor(() => expect(last(f)).toContain('state=in_transit'))
    await screen.findByText('Cliente Uno')
    fireEvent.click(screen.getByRole('button', { name: 'loadMore' }))
    await waitFor(() => expect(last(f)).toContain('cursor=CUR1'))
    expect(last(f)).toContain('state=in_transit')
  })

  it('"Clear filters" returns to Confirmados', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    await chooseSelect('stateFilter', 'state.finalized')
    await waitFor(() => expect(last(f)).toContain('state=finalized'))
    fireEvent.click(screen.getByRole('button', { name: 'clearFilters' }))
    await waitFor(() => expect(last(f)).toContain('state=confirmed'))
  })

  it.each(['wacrm:logistics-changed', 'wacrm:shipment-changed'])('%s reads the list again in any view (every row shows its state)', async (eventName) => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    // (the "En abandono" list has its own pre-existing refresh on shipment changes: only the order LIST requests count here)
    const listCalls = () => calls(f).filter((u) => u.startsWith('/api/orders/confirmed')).length
    const before = listCalls()
    window.dispatchEvent(new CustomEvent(eventName, { detail: { orderId: order().id } }))
    await waitFor(() => expect(listCalls()).toBeGreaterThan(before))
    expect(screen.queryByRole('status', { name: 'loading' })).toBeNull() // refreshed in place, never blanked
  })

  it('a payment change refreshes only an active Cobranza view', async () => {
    const f = answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    const listCalls = () => calls(f).filter((u) => u.startsWith('/api/orders/confirmed')).length
    const idle = listCalls()
    window.dispatchEvent(new CustomEvent('wacrm:payments-changed', { detail: { orderId: order().id } }))
    await new Promise((r) => setTimeout(r, 50))
    expect(listCalls()).toBe(idle)
  })
})

describe('ConfirmedOrdersWorkspace: selection and drawer', () => {
  it('opening an order marks its row selected, shows the full multi-product detail and the Open conversation link', async () => {
    answer({ orders: [multi(), order()], next_cursor: null })
    const { container } = render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Tres')
    expect(container.querySelector('[data-selected="true"]')).toBeNull()
    fireEvent.click(viewButtons()[0])
    const drawer = await screen.findByRole('dialog', { name: 'detailTitle' })
    expect(container.querySelectorAll('[data-selected="true"]')).toHaveLength(1)
    expect(viewButtons()[0].getAttribute('aria-pressed')).toBe('true')
    expect(viewButtons()[1].getAttribute('aria-pressed')).toBe('false')
    expect(within(drawer).getByText('detailProducts:{"count":2}')).toBeTruthy()
    expect(within(drawer).getByText('Producto C')).toBeTruthy()
    expect(within(drawer).getByText('Producto D')).toBeTruthy()
    expect(within(drawer).getByText('S/ 75.00')).toBeTruthy()
    expect(within(drawer).getByText('S/ 150.00')).toBeTruthy()
    expect(within(drawer).getAllByText('S/ 175.00').length).toBeGreaterThan(0)
    expect(within(drawer).getByText('shipping')).toBeTruthy()
    fireEvent.click(within(drawer).getByRole('button', { name: 'openChat' }))
    expect(push).toHaveBeenCalledWith(`/inbox?c=${CONV}`)
  })

  it('closing with X or Escape clears the visual selection', async () => {
    answer({ orders: [order()], next_cursor: null })
    const { container } = render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    fireEvent.click(viewButtons()[0])
    await screen.findByRole('dialog')
    fireEvent.click(screen.getByRole('button', { name: 'closeDetail' }))
    expect(screen.queryByRole('dialog')).toBeNull()
    expect(container.querySelector('[data-selected="true"]')).toBeNull()
    fireEvent.click(viewButtons()[0])
    await screen.findByRole('dialog')
    fireEvent.keyDown(window, { key: 'Escape' })
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull())
    expect(container.querySelector('[data-selected="true"]')).toBeNull()
  })

  it('an order without conversation renders normally and offers no Open conversation button', async () => {
    answer({ orders: [order({ conversation_id: null, department: null })], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: /openOrder/ }))
    const drawer = await screen.findByRole('dialog')
    expect(within(drawer).getByText('noChat')).toBeTruthy()
    expect(within(drawer).queryByRole('button', { name: 'openChat' })).toBeNull()
  })

  it('a legacy order shows its single line with no unit price (the snapshot only stores the total)', async () => {
    answer({ orders: [order()], next_cursor: null })
    render(<ConfirmedOrdersWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: /openOrder/ }))
    const drawer = await screen.findByRole('dialog')
    expect(within(drawer).getByText('Producto A')).toBeTruthy()
    expect(within(drawer).getAllByText('none').length).toBeGreaterThan(0)
  })
})

// ORD-STATUS-UI-01
describe('ConfirmedOrdersWorkspace: calculated state, default filter and what it must not break', () => {
  const STATES = [
    ['confirmed', /green-500/],
    ['processed', /amber-500/],
    ['in_transit', /blue-500/],
    ['at_destination', /teal-500/],
    ['finalized', /emerald-600/],
    ['not_found', /red-500/],
  ] as const
  const listUrls = (f: ReturnType<typeof vi.fn>) => f.mock.calls.map((c) => String(c[0])).filter((u) => u.startsWith('/api/orders/confirmed?'))
  const server = (byQuery: (url: URL) => unknown[], abandoned: string[] | null = null, directOrder: ReturnType<typeof order> | null = null) => {
    const f = vi.fn().mockImplementation(async (url: string) => {
      if (url.startsWith('/api/orders/confirmed?')) return new Response(JSON.stringify({ orders: byQuery(new URL('http://x' + url)), next_cursor: null }))
      if (directOrder && url === `/api/orders/confirmed/${directOrder.id}`) return new Response(JSON.stringify({ order: directOrder }))
      if (abandoned && url === '/api/orders/shalom/abandoned') return new Response(JSON.stringify({ order_ids: abandoned }))
      return new Response('{}', { status: 404 })
    })
    vi.stubGlobal('fetch', f)
    return f
  }

  it('opens on Confirmados and has no technical (delivery) selector', async () => {
    const f = server(() => [order({ ui_status: 'confirmed' })])
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(listUrls(f)[0]).toBe('/api/orders/confirmed?state=confirmed')
    expect(screen.queryByLabelText('statusFilter')).toBeNull()
    expect(screen.queryByText('allStatuses')).toBeNull()
    expect((screen.getByRole('button', { name: 'clearFilters' }) as HTMLButtonElement).disabled).toBe(true)
    expect(screen.getByText('delivery.held')).toBeTruthy() // the integration label stays
  })

  it.each(STATES)('%s: its own colour in the row and the same badge in the detail, whatever the filter says', async (state, colour) => {
    server(() => [order({ ui_status: state })]) // the filter still says "Confirmados"
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    const row = screen.getByText(`stateBadge.${state}`)
    expect(row.className).toMatch(colour)
    fireEvent.click(viewButtons()[0])
    const drawer = await screen.findByRole('dialog', { name: 'detailTitle' })
    expect(within(drawer).getByText(`stateBadge.${state}`).className).toBe(row.className)
  })

  it('an unknown state shows no state label (never a guess from the filter)', async () => {
    server(() => [order({ ui_status: null })])
    const { container } = render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(container.querySelector('[data-state]')).toBeNull()
  })

  it('the open order stays open when its own state changes and it leaves the view; a new search still drops it', async () => {
    let processed = false
    server((url) => {
      const q = url.searchParams.get('q')
      if (q === order().id) return [order({ ui_status: 'processed' })]
      if (q) return []
      return processed ? [multi({ ui_status: 'confirmed' })] : [order({ ui_status: 'confirmed' }), multi({ ui_status: 'confirmed' })]
    })
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    fireEvent.click(viewButtons()[0])
    await screen.findByRole('dialog', { name: 'detailTitle' })
    processed = true
    window.dispatchEvent(new CustomEvent('wacrm:logistics-changed', { detail: { orderId: order().id } }))
    const drawer = () => screen.getByRole('dialog', { name: 'detailTitle' })
    await waitFor(() => expect(within(drawer()).getByText('stateBadge.processed')).toBeTruthy())
    expect(within(drawer()).getByText('Cliente Uno')).toBeTruthy()
    expect(screen.getAllByRole('button', { name: /openOrder/ })).toHaveLength(1) // the row left Confirmados
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'nadie' } })
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'detailTitle' })).toBeNull(), { timeout: 3000 })
  })

  it('"En abandono" still finds orders that are not confirmed, and gives the default view back', async () => {
    const abandoned = order({ ui_status: 'at_destination' })
    const f = server((url) => (url.searchParams.get('state') === 'confirmed' ? [multi({ ui_status: 'confirmed' })] : [abandoned, multi({ ui_status: 'confirmed' })]), [abandoned.id as string])
    render(<ConfirmedOrdersWorkspace />)
    const chip = await screen.findByRole('button', { name: /abandonedFilter \(1\)/ })
    fireEvent.click(chip)
    expect(await screen.findByText('Cliente Uno')).toBeTruthy()
    expect(listUrls(f).at(-1)).not.toContain('state=')
    fireEvent.click(screen.getByRole('button', { name: /abandonedFilter \(1\)/ }))
    await waitFor(() => expect(listUrls(f).at(-1)).toContain('state=confirmed'))
  })

  it('a deep link ?order=<id> (En destino alert) still opens an order that is not confirmed', async () => {
    const target = order({ ui_status: 'at_destination' })
    window.history.replaceState(null, '', `/confirmed-orders?order=${target.id}`)
    try {
      const f = server((url) => (url.searchParams.get('state') === 'confirmed' ? [] : [target]), null, target)
      render(<ConfirmedOrdersWorkspace />)
      const drawer = await screen.findByRole('dialog', { name: 'detailTitle' })
      expect(within(drawer).getByText('stateBadge.at_destination')).toBeTruthy()
      expect(f.mock.calls.some(([url]) => url === `/api/orders/confirmed/${target.id}`)).toBe(true)
    } finally {
      window.history.replaceState(null, '', '/')
    }
  })
})

describe('ConfirmedOrdersWorkspace: remove from this list (ORD-CANCEL-UI-01)', () => {
  const trash = (name = 'Cliente Uno') => screen.getByRole('button', { name: `removeFromList:{"customer":"${name}"}` })
  const server = (exclusion: () => Promise<Response> = async () => new Response('{"excluded":true}'), page: () => unknown = () => ({ orders: [order(), multi()], next_cursor: null })) => {
    const f = vi.fn().mockImplementation(async (url: string, init?: RequestInit) => {
      if (init?.method === 'POST') return exclusion()
      if (url.startsWith('/api/orders/confirmed?')) return new Response(JSON.stringify(page()))
      return new Response('{}', { status: 404 })
    })
    vi.stubGlobal('fetch', f)
    return f
  }
  const writes = (f: ReturnType<typeof vi.fn>) => f.mock.calls.filter((c) => c[1]?.method && c[1].method !== 'GET')

  it('the trash button asks first, does not open the order, and Cancel writes nothing', async () => {
    const f = server()
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    fireEvent.click(trash())
    expect(await screen.findByText('removeTitle')).toBeTruthy()
    expect(screen.queryByText('detailTitle')).toBeNull()
    fireEvent.click(screen.getByText('removeCancel'))
    await waitFor(() => expect(screen.queryByText('removeTitle')).toBeNull())
    expect(writes(f)).toEqual([])
    expect(screen.getByText('Cliente Uno')).toBeTruthy()
  })

  it('on server success only that row leaves; a double click writes once', async () => {
    let release: (r: Response) => void = () => {}
    const f = server(() => new Promise<Response>((resolve) => (release = resolve)))
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    fireEvent.click(trash())
    const confirm = await screen.findByText('removeConfirm')
    fireEvent.click(confirm)
    fireEvent.click(confirm)
    expect(screen.getByText('Cliente Uno')).toBeTruthy() // not removed before the server answers
    release(new Response('{"excluded":true}'))
    await waitFor(() => expect(screen.queryByText('Cliente Uno')).toBeNull())
    expect(screen.getByText('Cliente Tres')).toBeTruthy()
    expect(writes(f)).toEqual([['/api/orders/confirmed/11111111-1111-4111-8111-111111111111/exclusion', { method: 'POST' }]])
  })

  it.each([
    ['server error', async () => new Response('{}', { status: 500 })],
    ['forbidden', async () => new Response('{}', { status: 403 })],
    ['network error', async () => Promise.reject(new Error('offline'))],
  ])('%s: the row stays and the dialog says so', async (_name, exclusion) => {
    server(exclusion)
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    fireEvent.click(trash())
    fireEvent.click(await screen.findByText('removeConfirm'))
    expect(await screen.findByRole('alert')).toBeTruthy()
    expect(screen.getByText('Cliente Uno')).toBeTruthy()
  })

  it('removing the last loaded row while more pages exist reloads the list', async () => {
    const pages = [{ orders: [order()], next_cursor: 'abc' }, { orders: [multi()], next_cursor: null }]
    let n = 0
    server(undefined, () => pages[Math.min(n++, 1)])
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    fireEvent.click(trash())
    fireEvent.click(await screen.findByText('removeConfirm'))
    expect(await screen.findByText('Cliente Tres')).toBeTruthy()
    expect(screen.queryByText('Cliente Uno')).toBeNull()
  })
})

// Alerts that still point at an order removed from the list: the server no longer returns it (nothing else about it changes).
describe('ConfirmedOrdersWorkspace: alerts that point at a removed order', () => {
  const REMOVED = '99999999-9999-4999-8999-999999999999'
  const server = (abandoned: string[]) => {
    const f = vi.fn().mockImplementation(async (url: string) => {
      if (url === '/api/orders/shalom/abandoned') return new Response(JSON.stringify({ order_ids: abandoned }))
      if (url.startsWith('/api/orders/confirmed?')) {
        return new Response(JSON.stringify(url.includes('cursor=') ? { orders: [multi()], next_cursor: null } : { orders: [order()], next_cursor: 'abc' }))
      }
      return new Response('{}', { status: 404 })
    })
    vi.stubGlobal('fetch', f)
    return f
  }
  // A missing direct link is fetched once by exact ID rather than paging through unrelated orders.
  const pages = (f: ReturnType<typeof vi.fn>) => f.mock.calls.map((c) => String(c[0])).filter((u) => u.startsWith('/api/orders/confirmed?') && !u.includes('state=')).length

  it('deep link ?order=<removed>: performs one exact lookup, opens nothing and shows a clear error', async () => {
    window.history.replaceState(null, '', `/confirmed-orders?order=${REMOVED}`)
    try {
      const f = server([])
      render(<ConfirmedOrdersWorkspace />)
      expect(await screen.findByRole('alert')).toHaveTextContent('No se pudo abrir el pedido solicitado')
      expect(f.mock.calls.filter(([url]) => url === `/api/orders/confirmed/${REMOVED}`)).toHaveLength(1)
      expect(screen.queryByRole('dialog', { name: 'detailTitle' })).toBeNull()
    } finally {
      window.history.replaceState(null, '', '/')
    }
  })

  it('"En abandono" with a removed order: pages to the end once and shows the empty notice, no error', async () => {
    const f = server([REMOVED])
    render(<ConfirmedOrdersWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: /abandonedFilter \(1\)/ }))
    expect(await screen.findByText('emptyFiltered')).toBeTruthy()
    expect(pages(f)).toBe(2)
    expect(screen.queryByText('error')).toBeNull()
  })
})

// Joint behaviour of both features on the integrated screen.
describe('ConfirmedOrdersWorkspace: remove from list together with the default state view', () => {
  it('a Confirmados row has both its state badge and the trash; removing it keeps the view and the filter', async () => {
    const f = vi.fn().mockImplementation(async (url: string, init?: RequestInit) => {
      if (init?.method === 'POST') return new Response('{"excluded":true}')
      if (url.startsWith('/api/orders/confirmed?')) return new Response(JSON.stringify({ orders: [order({ ui_status: 'confirmed' }), multi({ ui_status: 'confirmed' })], next_cursor: null }))
      return new Response('{}', { status: 404 })
    })
    vi.stubGlobal('fetch', f)
    render(<ConfirmedOrdersWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(screen.getAllByText('stateBadge.confirmed')).toHaveLength(2)
    fireEvent.click(viewButtons()[0])
    await screen.findByRole('dialog', { name: 'detailTitle' })
    fireEvent.click(screen.getByRole('button', { name: 'removeFromList:{"customer":"Cliente Uno"}' }))
    fireEvent.click(await screen.findByText('removeConfirm'))
    await waitFor(() => expect(screen.queryByText('Cliente Uno')).toBeNull())
    expect(screen.queryByRole('dialog', { name: 'detailTitle' })).toBeNull() // the removed order's detail closes
    expect(screen.getAllByText('stateBadge.confirmed')).toHaveLength(1)
    const lists = f.mock.calls.map((c) => String(c[0])).filter((u) => u.startsWith('/api/orders/confirmed?'))
    expect(lists.every((u) => u.includes('state=confirmed'))).toBe(true)
  })
})
