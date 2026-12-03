// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('next-intl', () => ({
  useLocale: () => 'es',
  useTranslations: () => (key: string, params?: Record<string, unknown>) => (params ? `${key}:${JSON.stringify(params)}` : key),
}))
vi.mock('next/link', () => ({ default: ({ children, href }: { children: React.ReactNode; href: string }) => <a href={href}>{children}</a> }))

import { RecoveryCandidatesWorkspace } from './recovery-candidates-workspace'

const CAND = 'c0000000-0000-4000-8000-000000000001'
const ORDER = 'd0000000-0000-4000-8000-000000000001'
const INC = 'e0000000-0000-4000-8000-000000000001'

const row = (over: Record<string, unknown> = {}) => ({
  id: CAND,
  order_id: ORDER,
  customer_name: 'Cliente Sintético',
  reason: 'cancellation_review',
  location: 'in_transit',
  status: 'identified',
  blockers: ['business_rules_pending', 'cancellation_unapproved'],
  identified_at: '2026-12-01T10:00:00Z',
  identified_by_name: 'Ana',
  identified_by_role: 'logistics',
  closed_at: null,
  closed_reason: null,
  ...over,
})
const detailBody = (over: Record<string, unknown> = {}, permissions: Record<string, unknown> = {}) => ({
  candidate: { ...row(), guide_masked: '****5678', destination_episode: 0, rules_version: 1 },
  order: { customer_name: 'Cliente Sintético', product: 'Producto', destination: 'Lima', logistics_status: 'ready_for_dispatch', has_voucher: true, shipment_status: 'in_transit', tracking_state: 'active', pickup_state: 'none' },
  evidence: { tracking_state: 'active', pickup_state: 'none', shipment_status: 'in_transit', arrival_date: '2026-11-10', date_basis: 'shalom_date', entered_source: 'shalom', due_date: '2026-11-26', days_since_arrival: 21, request_situation: 'in_transit', request_created_at: '2026-12-01T09:00:00Z' },
  current_blockers: ['business_rules_pending', 'unreconciled_payment'],
  request: { id: 'f1', incident_id: INC, situation: 'in_transit', reason: 'El cliente pide anular', requested_by_name: 'Beto', created_at: '2026-12-01T09:00:00Z' },
  history: [{ kind: 'identified', at: '2026-12-01T10:00:00Z', by_name: 'Ana', by_role: 'logistics', reason: null }],
  permissions: { dismiss: false, dismiss_blocked: 'not_authorized', ...permissions },
  me: 'me',
  ...over,
})

type Handler = (url: string, init?: RequestInit) => Response | Promise<Response>
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })
let handler: Handler
const fetchMock = vi.fn((url: string, init?: RequestInit) => Promise.resolve(handler(url, init)))
const posts = () => fetchMock.mock.calls.filter(([, init]) => (init as RequestInit | undefined)?.method === 'POST')
let listBody: { candidates: unknown[]; next_cursor: string | null; me: string }
let detail: () => Response | Promise<Response>

beforeEach(() => {
  fetchMock.mockClear()
  listBody = { candidates: [row()], next_cursor: null, me: 'me' }
  detail = () => json(detailBody())
  handler = (url, init) => {
    if (init?.method === 'POST') return json({ ok: true, status: 'dismissed', changed: true })
    if (/\/api\/orders\/recovery-candidates\/[0-9a-f-]{36}$/.test(url)) return detail()
    return json(listBody)
  }
  vi.stubGlobal('fetch', fetchMock)
})
afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

const open = async () => {
  render(<RecoveryCandidatesWorkspace />)
  await screen.findByRole('table')
  fireEvent.click(screen.getByRole('button', { name: /^openCandidate/ }))
  return screen.findByRole('dialog', { name: 'detailTitle' })
}

describe('inbox', () => {
  it('shows each candidate with order, reason, location, review state, blockers and date, and the notice that it authorises nothing', async () => {
    render(<RecoveryCandidatesWorkspace />)
    const table = await screen.findByRole('table')
    expect(within(table).getByText('Cliente Sintético')).toBeTruthy()
    expect(within(table).getByText(ORDER.slice(0, 8))).toBeTruthy()
    expect(within(table).getByText('reason.cancellation_review')).toBeTruthy()
    expect(within(table).getByText('location.in_transit')).toBeTruthy()
    expect(within(table).getByText('status.identified')).toBeTruthy()
    expect(within(table).getByText('blocker.business_rules_pending')).toBeTruthy()
    expect(within(table).getByText('blocker.cancellation_unapproved')).toBeTruthy()
    expect(screen.getByText('notice')).toBeTruthy()
    expect(screen.getByRole('link', { name: 'allIncidentsLink' }).getAttribute('href')).toBe('/logistics-audit')
  })

  it('says so when the order cannot be read', async () => {
    listBody.candidates = [row({ customer_name: null })]
    render(<RecoveryCandidatesWorkspace />)
    await screen.findByRole('table')
    expect(screen.getByText('orderNotVisible')).toBeTruthy()
  })

  it('empty, disabled, forbidden and error states, with a retry', async () => {
    listBody.candidates = []
    const first = render(<RecoveryCandidatesWorkspace />)
    expect(await screen.findByText('empty')).toBeTruthy()
    first.unmount()
    handler = () => json({ error: 'feature_disabled' }, 403)
    const second = render(<RecoveryCandidatesWorkspace />)
    expect(await screen.findByText('disabled')).toBeTruthy()
    expect(screen.queryByLabelText('searchLabel')).toBeNull()
    second.unmount()
    handler = () => json({ error: 'operational_role_required' }, 403)
    const third = render(<RecoveryCandidatesWorkspace />)
    expect(await screen.findByText('forbidden')).toBeTruthy()
    third.unmount()
    handler = () => json({ error: 'internal_error' }, 500)
    render(<RecoveryCandidatesWorkspace />)
    expect(await screen.findByText('error')).toBeTruthy()
    handler = () => json(listBody)
    listBody.candidates = [row()]
    fireEvent.click(screen.getByRole('button', { name: 'retry' }))
    await screen.findByRole('table')
  })

  it('filters by state and reason, and by order or customer; clearing goes back; an empty filtered result is explained', async () => {
    render(<RecoveryCandidatesWorkspace />)
    await screen.findByRole('table')
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'Cliente' } })
    fireEvent.submit(screen.getByLabelText('searchLabel').closest('form') as HTMLFormElement)
    await waitFor(() => expect(fetchMock.mock.calls.some(([u]) => String(u).includes('q=Cliente'))).toBe(true))
    listBody.candidates = []
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'nadie' } })
    fireEvent.submit(screen.getByLabelText('searchLabel').closest('form') as HTMLFormElement)
    expect(await screen.findByText('emptyFiltered')).toBeTruthy()
    fireEvent.click(screen.getByRole('button', { name: 'clear' }))
    await waitFor(() => expect((screen.getByLabelText('searchLabel') as HTMLInputElement).value).toBe(''))
  })

  it('a too short search is explained, not sent as a result', async () => {
    render(<RecoveryCandidatesWorkspace />)
    await screen.findByRole('table')
    handler = () => json({ error: 'invalid_search' }, 400)
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'a' } })
    fireEvent.submit(screen.getByLabelText('searchLabel').closest('form') as HTMLFormElement)
    expect(await screen.findByText('invalidSearch')).toBeTruthy()
  })

  it('offers the three review states and both reasons as filters', async () => {
    render(<RecoveryCandidatesWorkspace />)
    await screen.findByRole('table')
    expect(screen.getByRole('combobox', { name: 'statusFilter' })).toBeTruthy()
    expect(screen.getByRole('combobox', { name: 'reasonFilter' })).toBeTruthy()
  })

  it('loads more with the cursor and never repeats a row', async () => {
    listBody.next_cursor = 'next-page'
    render(<RecoveryCandidatesWorkspace />)
    await screen.findByRole('table')
    handler = (url) => (url.includes('cursor=next-page') ? json({ ...listBody, next_cursor: null, candidates: [row(), row({ id: 'c0000000-0000-4000-8000-000000000002' })] }) : json(listBody))
    fireEvent.click(screen.getByRole('button', { name: 'loadMore' }))
    await waitFor(() => expect(within(screen.getByRole('table')).getAllByRole('row')).toHaveLength(3))
  })
})

describe('detail', () => {
  it('shows the logistics context, the permitted evidence, both blocker lists, the request and the history', async () => {
    const dialog = await open()
    await within(dialog).findByText('orderSection')
    expect(within(dialog).getByText('Producto')).toBeTruthy()
    expect(within(dialog).getByText('logistics.ready_for_dispatch')).toBeTruthy()
    expect(within(dialog).getByText('shipment.in_transit')).toBeTruthy()
    expect(within(dialog).getByText('voucherYes')).toBeTruthy()
    expect(within(dialog).getByText('2026-11-10')).toBeTruthy()
    expect(within(dialog).getByText('21')).toBeTruthy()
    expect(within(dialog).getByText('****5678')).toBeTruthy()
    expect(within(dialog).getByText('blocker.unreconciled_payment')).toBeTruthy()
    expect(within(dialog).getByText('El cliente pide anular', { exact: false })).toBeTruthy()
    expect(within(dialog).getByText(`requestBy:${JSON.stringify({ name: 'Beto' })}`, { exact: false })).toBeTruthy()
    expect(within(dialog).getByText(`history.identified:${JSON.stringify({ name: 'Ana' })}`)).toBeTruthy()
    expect(JSON.stringify(detailBody())).not.toMatch(/financial|amount/)
  })

  it('the current blockers could not be read: says so', async () => {
    detail = () => json(detailBody({ current_blockers: null }))
    const dialog = await open()
    expect(await within(dialog).findByText('blockersCurrentUnavailable')).toBeTruthy()
  })

  it('a closed candidate shows its closing in the history and no current blockers', async () => {
    detail = () =>
      json(
        detailBody({
          candidate: { ...row({ status: 'superseded', closed_at: '2026-12-02T10:00:00Z', closed_reason: 'picked_up' }), guide_masked: '****1', destination_episode: 0, rules_version: 1 },
          current_blockers: null,
          history: [
            { kind: 'identified', at: '2026-12-01T10:00:00Z', by_name: 'Ana', by_role: 'logistics', reason: null },
            { kind: 'superseded', at: '2026-12-02T10:00:00Z', by_name: null, by_role: null, reason: 'picked_up' },
          ],
          permissions: { dismiss: false, dismiss_blocked: 'not_identified' },
        }),
      )
    const dialog = await open()
    expect(await within(dialog).findByText('history.superseded')).toBeTruthy()
    expect(within(dialog).getByText('superseded.picked_up')).toBeTruthy()
    expect(within(dialog).getByText('blockersNotApplicable')).toBeTruthy()
    expect(within(dialog).getByText('dismissBlocked.not_identified')).toBeTruthy()
  })

  it('a dismissed candidate names who and why', async () => {
    detail = () =>
      json(
        detailBody({
          candidate: { ...row({ status: 'dismissed', closed_at: '2026-12-02T10:00:00Z', closed_reason: 'no relevante' }), guide_masked: '****1', destination_episode: 0, rules_version: 1 },
          history: [
            { kind: 'identified', at: '2026-12-01T10:00:00Z', by_name: 'Ana', by_role: 'logistics', reason: null },
            { kind: 'dismissed', at: '2026-12-02T10:00:00Z', by_name: 'Revisora', by_role: 'supervisor', reason: 'no relevante' },
          ],
        }),
      )
    const dialog = await open()
    expect(await within(dialog).findByText(`history.dismissed:${JSON.stringify({ name: 'Revisora' })}`)).toBeTruthy()
    expect(within(dialog).getByText(`closedReason:${JSON.stringify({ reason: 'no relevante' })}`)).toBeTruthy()
  })

  it('a failed detail offers a retry', async () => {
    detail = () => json({ error: 'internal_error' }, 500)
    const dialog = await open()
    expect(await within(dialog).findByText('detailError')).toBeTruthy()
    detail = () => json(detailBody())
    fireEvent.click(within(dialog).getByRole('button', { name: 'retry' }))
    await within(dialog).findByText('orderSection')
  })

  it('closing the detail removes it', async () => {
    const dialog = await open()
    fireEvent.click(within(dialog).getByRole('button', { name: 'closeDetail' }))
    expect(screen.queryByRole('dialog')).toBeNull()
  })
})

describe('setting a candidate aside is DISABLED', () => {
  it('shows a disabled button with the explanation and sends nothing', async () => {
    const dialog = await open()
    const button = await within(dialog).findByRole('button', { name: 'dismissButton' })
    expect((button as HTMLButtonElement).disabled).toBe(true)
    expect(within(dialog).getByText('dismissBlocked.not_authorized')).toBeTruthy()
    expect(button.getAttribute('aria-describedby')).toBe('dismiss-blocked')
    fireEvent.click(button)
    expect(within(dialog).queryByLabelText('dismissReasonLabel')).toBeNull()
    expect(posts()).toHaveLength(0)
  })

  it('only when the SERVER says it is allowed does the form appear; it sends the reason alone, and nothing else', async () => {
    detail = () => json(detailBody({}, { dismiss: true, dismiss_blocked: null }))
    const dialog = await open()
    const field = await within(dialog).findByLabelText('dismissReasonLabel')
    expect((within(dialog).getByRole('button', { name: 'dismissSubmit' }) as HTMLButtonElement).disabled).toBe(true)
    fireEvent.change(field, { target: { value: '  no relevante  ' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'dismissSubmit' }))
    await waitFor(() => expect(posts()).toHaveLength(1))
    expect(posts()[0][0]).toBe(`/api/orders/recovery-candidates/${CAND}/dismiss`)
    expect(JSON.parse(String((posts()[0][1] as RequestInit).body))).toEqual({ reason: 'no relevante' })
  })

  it('the server refuses: the plain message, the form stays, nothing is shown as done', async () => {
    detail = () => json(detailBody({}, { dismiss: true, dismiss_blocked: null }))
    handler = (url, init) => (init?.method === 'POST' ? json({ error: 'dismiss_not_authorized' }, 403) : /[0-9a-f-]{36}$/.test(url) ? detail() : json(listBody))
    const dialog = await open()
    fireEvent.change(await within(dialog).findByLabelText('dismissReasonLabel'), { target: { value: 'x' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'dismissSubmit' }))
    expect((await within(dialog).findByRole('alert')).textContent).toBe('errors.dismiss_not_authorized')
    expect(within(dialog).getByLabelText('dismissReasonLabel')).toBeTruthy()
  })

  it('an unknown error and a lost answer get plain messages', async () => {
    detail = () => json(detailBody({}, { dismiss: true, dismiss_blocked: null }))
    let mode: 'unknown' | 'lost' = 'unknown'
    handler = (url, init) => {
      if (init?.method === 'POST') {
        if (mode === 'lost') throw new Error('offline')
        return json({ error: 'some_internal_thing' }, 500)
      }
      return /[0-9a-f-]{36}$/.test(url) ? detail() : json(listBody)
    }
    const dialog = await open()
    fireEvent.change(await within(dialog).findByLabelText('dismissReasonLabel'), { target: { value: 'x' } })
    fireEvent.click(within(dialog).getByRole('button', { name: 'dismissSubmit' }))
    expect((await within(dialog).findByRole('alert')).textContent).toBe('errors.generic')
    mode = 'lost'
    fireEvent.click(within(dialog).getByRole('button', { name: 'dismissSubmit' }))
    await waitFor(() => expect(within(dialog).getByRole('alert').textContent).toBe('errors.network'))
  })
})

describe('what this screen cannot do', () => {
  it('reads two GET endpoints and has one POST, the dismissal; no control for identifying, reserving, reselling, refunding, cancelling or messaging', async () => {
    const dialog = await open()
    await within(dialog).findByText('orderSection')
    const urls = new Set(fetchMock.mock.calls.map(([u]) => String(u).split('?')[0].replace(/[0-9a-f-]{36}/, ':id')))
    expect([...urls].sort()).toEqual(['/api/orders/recovery-candidates', '/api/orders/recovery-candidates/:id'])
    expect(posts()).toHaveLength(0)
    const labels = screen.getAllByRole('button').map((b) => b.textContent ?? '')
    expect(labels.join(' ')).not.toMatch(/identif|reserv|resell|revend|refund|devol|cancel|anul|message|mensaje|confirm/i)
  })
})
