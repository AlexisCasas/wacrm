// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('next-intl', () => ({
  useLocale: () => 'es',
  useTranslations: () => (key: string, params?: Record<string, unknown>) => (params ? `${key}:${JSON.stringify(params)}` : key),
}))
vi.mock('next/link', () => ({ default: ({ children, href }: { children: React.ReactNode; href: string }) => <a href={href}>{children}</a> }))

import { LateCancellationsWorkspace } from './late-cancellations-workspace'

const ORDER = 'd0000000-0000-4000-8000-000000000001'
const INC = 'c0000000-0000-4000-8000-000000000001'
const REQ = 'f0000000-0000-4000-8000-000000000001'

const request = (over: Record<string, unknown> = {}) => ({
  id: REQ,
  order_id: ORDER,
  customer_name: 'Cliente Sintético',
  incident_id: INC,
  incident_status: 'detected',
  incident_assignee: null,
  situation: 'in_transit',
  reason: 'El cliente pide anular',
  requested_by_name: 'Ana',
  requested_by_role: 'logistics',
  created_at: '2026-12-01T10:00:00Z',
  facts: { logistics_status: 'ready_for_dispatch', has_voucher: true, shipment_status: 'in_transit', tracking_state: 'active', pickup_state: 'none' },
  ...over,
})
const candidate = (over: Record<string, unknown> = {}) => ({
  id: ORDER,
  customer_name: 'Cliente Sintético',
  product: 'Producto',
  destination: 'Lima',
  logistics_status: 'packing',
  shipment_status: null,
  tracking_state: null,
  pickup_state: null,
  has_voucher: true,
  eligibility: { eligible: true, situation: 'voucher' },
  open_request: null,
  ...over,
})

type Handler = (url: string, init?: RequestInit) => Response | Promise<Response>
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })
let handler: Handler
const fetchMock = vi.fn((url: string, init?: RequestInit) => Promise.resolve(handler(url, init)))
const posts = () => fetchMock.mock.calls.filter(([, init]) => (init as RequestInit | undefined)?.method === 'POST')
const postBody = (i: number) => JSON.parse(String((posts()[i][1] as RequestInit).body))

let listBody: { requests: unknown[]; next_cursor: string | null; me: string; area: string }
let created: Response | (() => Response | Promise<Response>)

beforeEach(() => {
  fetchMock.mockClear()
  listBody = { requests: [request()], next_cursor: null, me: 'me', area: 'logistics' }
  created = json({ ok: true, created: true, replayed: false, already_open: false, request_id: REQ, incident_id: INC, situation: 'voucher' }, 201)
  handler = (url, init) => {
    if (init?.method === 'POST') return typeof created === 'function' ? created() : created.clone()
    if (url.startsWith('/api/orders/late-cancellations/orders')) return json({ orders: [candidate()] })
    return json(listBody)
  }
  vi.stubGlobal('fetch', fetchMock)
})
afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

const search = async (q = 'Cliente') => {
  fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: q } })
  fireEvent.click(screen.getByRole('button', { name: 'search' }))
  await screen.findByRole('list', { name: 'results' })
}
const choose = async () => {
  fireEvent.click(await screen.findByRole('button', { name: /^select Cliente Sintético/ }))
  await screen.findByLabelText('selected')
}
const write = (text: string) => fireEvent.change(screen.getByLabelText('reasonLabel'), { target: { value: text } })

describe('list of requests', () => {
  it('shows the request with order, situation, requester, date and the linked AUD-12 incident', async () => {
    render(<LateCancellationsWorkspace />)
    const table = await screen.findByRole('table')
    expect(within(table).getByText('Cliente Sintético')).toBeTruthy()
    expect(within(table).getByText('situation.in_transit')).toBeTruthy()
    expect(within(table).getByText('El cliente pide anular')).toBeTruthy()
    expect(within(table).getByText('Ana')).toBeTruthy()
    expect(within(table).getByText('role.logistics')).toBeTruthy()
    expect(within(table).getByText('incidentStatus.detected')).toBeTruthy()
    expect(within(table).getByText(`incidentRef:${JSON.stringify({ ref: INC.slice(0, 8) })}`)).toBeTruthy()
    expect(screen.getByRole('link', { name: 'allIncidentsLink' }).getAttribute('href')).toBe('/logistics-audit')
  })

  it('says so when the order or the incident cannot be read', async () => {
    listBody.requests = [request({ customer_name: null, incident_status: null })]
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    expect(screen.getByText('orderNotVisible')).toBeTruthy()
    expect(screen.getByText('incidentNotVisible')).toBeTruthy()
  })

  it('empty, disabled, forbidden and error states', async () => {
    listBody.requests = []
    const { unmount } = render(<LateCancellationsWorkspace />)
    expect(await screen.findByText('empty')).toBeTruthy()
    unmount()
    handler = () => json({ error: 'feature_disabled' }, 403)
    const second = render(<LateCancellationsWorkspace />)
    expect(await screen.findByText('disabled')).toBeTruthy()
    expect(screen.queryByLabelText('searchLabel')).toBeNull()
    second.unmount()
    handler = () => json({ error: 'operational_role_required' }, 403)
    const third = render(<LateCancellationsWorkspace />)
    expect(await screen.findByText('forbidden')).toBeTruthy()
    third.unmount()
    handler = () => json({ error: 'internal_error' }, 500)
    render(<LateCancellationsWorkspace />)
    expect(await screen.findByText('error')).toBeTruthy()
    expect(screen.getByRole('button', { name: 'retry' })).toBeTruthy()
  })

  it('searches the list by order reference and asks the server again; a bad reference is explained', async () => {
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    fireEvent.change(screen.getByLabelText('listSearchLabel'), { target: { value: 'd0000000' } })
    fireEvent.submit(screen.getByLabelText('listSearchLabel').closest('form') as HTMLFormElement)
    await waitFor(() => expect(fetchMock.mock.calls.some(([u]) => String(u).includes('q=d0000000'))).toBe(true))
    handler = () => json({ error: 'invalid_search' }, 400)
    fireEvent.change(screen.getByLabelText('listSearchLabel'), { target: { value: 'zz' } })
    fireEvent.submit(screen.getByLabelText('listSearchLabel').closest('form') as HTMLFormElement)
    expect(await screen.findByText('invalidSearch')).toBeTruthy()
  })

  it('loads more with the cursor and never repeats a row', async () => {
    listBody.next_cursor = 'next-page'
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    handler = (url) => (url.includes('cursor=next-page') ? json({ ...listBody, next_cursor: null, requests: [request(), request({ id: 'f0000000-0000-4000-8000-000000000002', incident_id: 'c0000000-0000-4000-8000-000000000002' })] }) : json(listBody))
    fireEvent.click(screen.getByRole('button', { name: 'loadMore' }))
    await waitFor(() => expect(within(screen.getByRole('table')).getAllByRole('row')).toHaveLength(3))
  })
})

describe('new request', () => {
  it('asks for at least 2 characters before searching', async () => {
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    fetchMock.mockClear()
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'a' } })
    fireEvent.click(screen.getByRole('button', { name: 'search' }))
    expect(await screen.findByText('searchHint')).toBeTruthy()
    expect(fetchMock).not.toHaveBeenCalled()
  })

  it('shows the state and the eligibility of the chosen order, then registers the request and refreshes the list', async () => {
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    expect(screen.getByText('eligibility.voucher')).toBeTruthy()
    await choose()
    const chosen = screen.getByLabelText('selected')
    expect(within(chosen).getByText('logistics.packing')).toBeTruthy()
    expect(within(chosen).getByText('voucherYes')).toBeTruthy()
    expect(within(chosen).getByText('noShipment')).toBeTruthy()
    expect((screen.getByRole('button', { name: 'submit' }) as HTMLButtonElement).disabled).toBe(true)
    write('  El cliente pide anular  ')
    fetchMock.mockClear()
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    await screen.findByText(`success:${JSON.stringify({ ref: INC.slice(0, 8) })}`)
    expect(posts()).toHaveLength(1)
    expect(posts()[0][0]).toBe('/api/orders/late-cancellations')
    expect(postBody(0)).toEqual({ order_id: ORDER, reason: 'El cliente pide anular', request_key: expect.stringMatching(/^[A-Za-z0-9._-]{8,80}$/) })
    // nothing but the order, the reason and the key is sent: the account and the actor are the server's business
    expect(Object.keys(postBody(0)).sort()).toEqual(['order_id', 'reason', 'request_key'])
    // the form is reset and the list is read again
    await waitFor(() => expect(fetchMock.mock.calls.filter(([u, i]) => String(u).startsWith('/api/orders/late-cancellations?') && !(i as RequestInit | undefined)?.method)).not.toHaveLength(0))
    expect(screen.queryByLabelText('selected')).toBeNull()
  })

  it('an order that cannot take a request shows why and offers no way to send it', async () => {
    handler = (url, init) =>
      init?.method === 'POST' ? json({}) : url.includes('/orders?') ? json({ orders: [candidate({ eligibility: { eligible: false, reason: 'order_closed' } })] }) : json(listBody)
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    expect(screen.getAllByText('eligibility.order_closed').length).toBeGreaterThan(0)
    expect(screen.queryByLabelText('reasonLabel')).toBeNull()
    expect(screen.queryByRole('button', { name: 'submit' })).toBeNull()
    expect(posts()).toHaveLength(0)
  })

  it('an order that already has an open request is reported with its incident', async () => {
    handler = (url, init) =>
      init?.method === 'POST'
        ? json({})
        : url.includes('/orders?')
          ? json({ orders: [candidate({ eligibility: { eligible: false, reason: 'already_open' }, open_request: { request_id: REQ, incident_id: INC } })] })
          : json(listBody)
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    expect(screen.getByText(`eligibility.already_open:${JSON.stringify({ ref: INC.slice(0, 8) })}`)).toBeTruthy()
    await choose()
    expect(screen.queryByRole('button', { name: 'submit' })).toBeNull()
  })

  it('shows the shipment, tracking and pickup state of an order at the agency', async () => {
    handler = (url, init) =>
      init?.method === 'POST'
        ? json({})
        : url.includes('/orders?')
          ? json({ orders: [candidate({ shipment_status: 'at_destination', tracking_state: 'active', pickup_state: 'abandoned', eligibility: { eligible: true, situation: 'at_destination' } })] })
          : json(listBody)
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    const chosen = screen.getByLabelText('selected')
    expect(within(chosen).getByText('shipment.at_destination')).toBeTruthy()
    expect(within(chosen).getByText('tracking.active')).toBeTruthy()
    expect(within(chosen).getByText('pickup.abandoned')).toBeTruthy()
  })

  it('no results: says so, offers nothing to send', async () => {
    handler = (url) => (url.includes('/orders?') ? json({ orders: [] }) : json(listBody))
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'nadie' } })
    fireEvent.click(screen.getByRole('button', { name: 'search' }))
    expect(await screen.findByText('noOrders')).toBeTruthy()
  })

  it('the reason is limited to 300 characters and counted', async () => {
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    expect((screen.getByLabelText('reasonLabel') as HTMLTextAreaElement).maxLength).toBe(300)
    write('abc')
    expect(screen.getByText(`reasonCount:${JSON.stringify({ count: 3 })}`)).toBeTruthy()
  })

  it('a double click sends ONE request', async () => {
    let release: (r: Response) => void = () => undefined
    created = () => new Promise<Response>((resolve) => (release = resolve))
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo')
    const button = screen.getByRole('button', { name: 'submit' })
    fireEvent.click(button)
    fireEvent.click(button)
    fireEvent.submit(button.closest('form') as HTMLFormElement)
    await waitFor(() => expect((screen.getByRole('button', { name: 'submitting' }) as HTMLButtonElement).disabled).toBe(true))
    expect(posts()).toHaveLength(1)
    release(json({ ok: true, created: true, replayed: false, already_open: false, request_id: REQ, incident_id: INC, situation: 'voucher' }, 201))
    await screen.findByText(/^success/)
    expect(posts()).toHaveLength(1)
  })

  it('a lost answer: the retry sends the SAME key; a different reason is a different request', async () => {
    let attempt = 0
    created = () => {
      attempt += 1
      if (attempt === 1) throw new Error('offline')
      return json({ ok: true, created: false, replayed: true, already_open: false, request_id: REQ, incident_id: INC, situation: 'voucher' })
    }
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    expect(await screen.findByText('errors.network')).toBeTruthy()
    // the form keeps what was typed and can be pressed again
    expect((screen.getByLabelText('reasonLabel') as HTMLTextAreaElement).value).toBe('motivo')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    await screen.findByText(`replayed:${JSON.stringify({ ref: INC.slice(0, 8) })}`)
    expect(postBody(1).request_key).toBe(postBody(0).request_key)
  })

  it('another reason uses another key', async () => {
    created = json({ error: 'order_closed' }, 409)
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo uno')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    await screen.findByText('errors.order_closed')
    write('motivo dos')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    await waitFor(() => expect(posts()).toHaveLength(2))
    expect(postBody(1).request_key).not.toBe(postBody(0).request_key)
  })

  it.each([
    ['order_cancelled', 409],
    ['order_closed', 409],
    ['use_existing_cancellation', 409],
    ['feature_disabled', 403],
    ['forbidden', 403],
    ['not_found', 404],
    ['request_key_conflict', 409],
    ['reason_too_long', 400],
  ])('the database says %s: understandable message, the form stays, nothing is refreshed as if registered', async (code, status) => {
    created = json({ error: code }, status)
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    const alert = await screen.findByRole('alert')
    expect(alert.textContent).toBe(`errors.${code}`)
    expect(screen.getByLabelText('selected')).toBeTruthy()
    expect((screen.getByLabelText('reasonLabel') as HTMLTextAreaElement).value).toBe('motivo')
  })

  it('an unknown error code and a 429 get a plain message, never the raw code', async () => {
    created = json({ error: 'some_internal_thing' }, 500)
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    expect((await screen.findByRole('alert')).textContent).toBe('errors.generic')
    created = json({ error: 'rate_limited' }, 429)
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    await waitFor(() => expect(screen.getByRole('alert').textContent).toBe('errors.rate_limited'))
  })

  it('the order already had an open request: says so and creates nothing new', async () => {
    created = json({ ok: true, created: false, replayed: false, already_open: true, request_id: REQ, incident_id: INC, situation: 'voucher' })
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    expect(await screen.findByText(`alreadyOpen:${JSON.stringify({ ref: INC.slice(0, 8) })}`)).toBeTruthy()
  })

  it('a blank reason is never sent', async () => {
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('   ')
    expect((screen.getByRole('button', { name: 'submit' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.submit(screen.getByLabelText('reasonLabel').closest('form') as HTMLFormElement)
    expect(await screen.findByText('errors.reason_required')).toBeTruthy()
    expect(posts()).toHaveLength(0)
  })
})

describe('what this screen cannot do', () => {
  it('only reads two endpoints and writes to one; it has no control for cancelling, approving, refunding or messaging', async () => {
    render(<LateCancellationsWorkspace />)
    await screen.findByRole('table')
    await search()
    await choose()
    write('motivo')
    fireEvent.click(screen.getByRole('button', { name: 'submit' }))
    await screen.findByText(/^success/)
    const urls = new Set(fetchMock.mock.calls.map(([u]) => String(u).split('?')[0]))
    expect([...urls].sort()).toEqual(['/api/orders/late-cancellations', '/api/orders/late-cancellations/orders'])
    expect(posts().every(([u]) => u === '/api/orders/late-cancellations')).toBe(true)
    const buttons = screen.getAllByRole('button').map((b) => b.textContent ?? '')
    expect(buttons.join(' ')).not.toMatch(/cancel|anul|approve|aprob|refund|devol|reject|message|mensaje|resell/i)
  })
})
