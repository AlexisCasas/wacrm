// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor, within } from '@testing-library/react'

vi.mock('next-intl', () => ({
  useLocale: () => 'es',
  useTranslations: () => (key: string, params?: Record<string, unknown>) => (params ? `${key}:${JSON.stringify(params)}` : key),
}))
vi.mock('next/link', () => ({ default: ({ children, href }: { children: React.ReactNode; href: string }) => <a href={href}>{children}</a> }))
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn() } }))

import { IncidentsWorkspace } from './incidents-workspace'

const INC = 'c0000000-0000-4000-8000-000000000001'
const row = (over: Record<string, unknown> = {}) => ({
  id: INC,
  type_code: 'AUD-07',
  type_title: 'Plantilla fallida',
  cause: null,
  subject_kind: 'order',
  order_id: 'd0000000-0000-4000-8000-000000000001',
  customer_name: 'Cliente Sintético',
  document_id: null,
  priority: 'medium',
  status: 'detected',
  assignee_user_id: null,
  assignee_name: null,
  detected_at: '2026-11-30T10:00:00Z',
  updated_at: '2026-11-30T11:00:00Z',
  row_version: 1,
  reopen_count: 0,
  ...over,
})
const detailBody = (over: Record<string, unknown> = {}, permissions: Record<string, boolean> = {}) => ({
  incident: { ...row(over), area: 'logistics', action: null, resolution: null, resolved_at: null, resolved_by_name: null },
  order: { id: 'd0000000-0000-4000-8000-000000000001', customer_name: 'Cliente Sintético', product: 'Prod', total: 10, destination: 'Lima' },
  documents: [],
  events: [{ id: 'ev1', version: 1, event_type: 'created', from_status: null, to_status: 'detected', actor_name: null, reason: null, previous_resolution: null, trigger: null, created_at: '2026-11-30T10:00:00Z' }],
  evidence: [{ id: 'e1', event_id: 'ev1', kind: 'note', ref_id: null, note: 'template=packaging', created_at: '2026-11-30T10:00:00Z' }],
  permissions: { take: true, assign: false, resolve: false, reopen: false, evidence: true, ...permissions },
  me: 'me',
})

type Handler = (url: string, init?: RequestInit) => Response | Promise<Response>
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status })
let server: { list: Handler; detail: Handler; action: Handler }
const fetched = vi.fn()
const urls = () => fetched.mock.calls.map((c) => String(c[0]))
const listUrls = () => urls().filter((u) => /^\/api\/orders\/incidents\?/.test(u))
const posts = () => fetched.mock.calls.filter((c) => (c[1] as RequestInit | undefined)?.method === 'POST').map((c) => JSON.parse(String((c[1] as RequestInit).body)))

beforeEach(() => {
  server = {
    list: () => json({ incidents: [row()], next_cursor: null, me: 'me' }),
    detail: () => json(detailBody()),
    action: () => json({ ok: true, status: 'in_progress', row_version: 2, changed: true }),
  }
  fetched.mockReset().mockImplementation(async (url: string, init?: RequestInit) => {
    if (init?.method === 'POST') return server.action(url, init)
    if (url.includes('/assignees')) return json({ assignees: [{ user_id: 'u2', name: 'Persona Dos', operational_role: 'logistics' }] })
    if (/\/incidents\/c0/.test(url)) return server.detail(url)
    return server.list(url)
  })
  vi.stubGlobal('fetch', fetched)
})
afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

const openDrawer = async () => {
  render(<IncidentsWorkspace />)
  fireEvent.click(await screen.findByRole('button', { name: /openIncident/ }))
  return await screen.findByRole('dialog')
}

describe('incidents inbox: list', () => {
  it('shows the row with type, order, priority, state and responsible', async () => {
    render(<IncidentsWorkspace />)
    const table = await screen.findByRole('table')
    for (const text of ['typeNames.AUD-07', 'Cliente Sintético', 'd0000000', 'priority.medium', 'status.detected', 'unassigned']) {
      expect(within(table).getByText(text)).toBeTruthy()
    }
    expect(within(table).queryByText('AUD-07')).toBeNull()
    expect(screen.getByText('metricVisible')).toBeTruthy()
  })

  it.each(['detected', 'in_progress', 'resolved'])('state %s has its own label and colour', async (status) => {
    server.list = () => json({ incidents: [row({ status })], next_cursor: null, me: 'me' })
    render(<IncidentsWorkspace />)
    const badge = within(await screen.findByRole('table')).getByText(`status.${status}`)
    expect(badge.className).toContain({ detected: 'amber', in_progress: 'sky', resolved: 'emerald' }[status]!)
  })

  it('search goes to the server; an invalid reference is explained', async () => {
    render(<IncidentsWorkspace />)
    await screen.findByRole('table')
    server.list = () => json({ error: 'invalid_search' }, 400)
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'abc' } })
    fireEvent.click(screen.getByRole('button', { name: 'search' }))
    expect((await screen.findByRole('alert')).textContent).toBe('invalidSearch')
    expect(listUrls().at(-1)).toContain('q=abc')
  })

  it('loads the next page with the cursor and never duplicates a row', async () => {
    server.list = (url) =>
      url.includes('cursor=next')
        ? json({ incidents: [row(), row({ id: 'c0000000-0000-4000-8000-000000000002', type_code: 'AUD-08', type_title: 'No encontrado en Shalom' })], next_cursor: null, me: 'me' })
        : json({ incidents: [row()], next_cursor: 'next', me: 'me' })
    render(<IncidentsWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: 'loadMore' }))
    await screen.findByText('typeNames.AUD-08')
    expect(screen.getAllByText('typeNames.AUD-07')).toHaveLength(1)
    expect(screen.queryByRole('button', { name: 'loadMore' })).toBeNull()
  })

  it.each([
    ['empty', () => json({ incidents: [], next_cursor: null, me: 'me' })],
    ['disabled', () => json({ error: 'feature_disabled' }, 403)],
    ['forbidden', () => json({ error: 'operational_role_required' }, 403)],
  ])('%s state', async (text, handler) => {
    server.list = handler
    render(<IncidentsWorkspace />)
    expect(await screen.findByText(text)).toBeTruthy()
    expect(screen.queryByRole('table')).toBeNull()
  })

  it('an error can be retried', async () => {
    server.list = () => json({ error: 'internal_error' }, 500)
    render(<IncidentsWorkspace />)
    const retry = await screen.findByRole('button', { name: 'retry' })
    server.list = () => json({ incidents: [row()], next_cursor: null, me: 'me' })
    fireEvent.click(retry)
    expect(await screen.findByRole('table')).toBeTruthy()
  })
})

describe('incidents inbox: unsolved first, history and real counts', () => {
  const overview = { incidents: 7, orders: 5, high: 2, unassigned: 3, in_progress: 1, historical: 4 }

  it('opens on what is still unsolved and shows the server counts, incidents apart from orders', async () => {
    server.list = () => json({ incidents: [row()], next_cursor: null, me: 'me', overview })
    render(<IncidentsWorkspace />)
    await screen.findByRole('table')
    expect(listUrls().at(-1)).toContain('state=open')
    expect(screen.getByText('metricIncidents').nextSibling?.textContent).toBe('7')
    expect(screen.getByText('metricOrders').nextSibling?.textContent).toBe('5')
    expect(screen.queryByText('metricVisible')).toBeNull()
  })

  it('marks a historical one, its start date, and a problem the data no longer shows', async () => {
    server.list = () =>
      json({ incidents: [row({ origin: 'historical', work_state: 'pending', problem_at: '2026-11-01T10:00:00Z', problem_at_known: true, condition_present: false })], next_cursor: null, me: 'me' })
    render(<IncidentsWorkspace />)
    const table = await screen.findByRole('table')
    expect(within(table).getByText(/historicalTag/).textContent).toContain('problemSince')
    expect(within(table).getByText('conditionGone')).toBeTruthy()
    expect(within(table).getByText('workState.pending')).toBeTruthy()
  })

  it('sends the date range for the chosen date', async () => {
    render(<IncidentsWorkspace />)
    await screen.findByRole('table')
    fireEvent.change(screen.getByLabelText('dateFrom'), { target: { value: '2026-11-01' } })
    await waitFor(() => expect(listUrls().at(-1)).toContain('problem_from=2026-11-01'))
    fireEvent.change(screen.getByLabelText('dateBy'), { target: { value: 'detected' } })
    await waitFor(() => expect(listUrls().at(-1)).toContain('detected_from=2026-11-01'))
  })

  it('dismissing needs a reason and sends only that', async () => {
    server.detail = () => json(detailBody({}, { dismiss: true }))
    const drawer = await openDrawer()
    fireEvent.click(await within(drawer).findByRole('button', { name: 'dismiss' }))
    const confirm = within(drawer).getByRole('button', { name: 'confirm' }) as HTMLButtonElement
    expect(confirm.disabled).toBe(true)
    fireEvent.change(within(drawer).getByRole('textbox'), { target: { value: 'pedido de prueba' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(posts()).toHaveLength(1))
    expect(posts()[0]).toMatchObject({ action: 'dismiss', reason: 'pedido de prueba', expected_version: 1 })
    expect(posts()[0].evidence).toBeUndefined()
  })
})

describe('incidents inbox: detail and actions', () => {
  it('shows order, history, evidence and only the offered actions', async () => {
    const drawer = await openDrawer()
    expect(await within(drawer).findByText('event.created')).toBeTruthy()
    expect(within(drawer).getByText(/template=packaging/)).toBeTruthy()
    expect(within(drawer).getByRole('button', { name: 'take' })).toBeTruthy()
    for (const name of ['resolve', 'reopen', 'assign']) expect(within(drawer).queryByRole('button', { name })).toBeNull()
  })

  it('after a successful action it shows what the SERVER answers', async () => {
    const drawer = await openDrawer()
    server.detail = () => json(detailBody({ status: 'in_progress', assignee_name: 'Persona Real', row_version: 2 }, { take: false }))
    fireEvent.click(await within(drawer).findByRole('button', { name: 'take' }))
    await waitFor(() => expect(within(screen.getByRole('table')).getByText('Persona Real')).toBeTruthy())
    expect(posts()).toEqual([{ action: 'take', expected_version: 1, request_key: expect.any(String) }])
  })

  it('a version conflict offers to refresh and does not write again by itself', async () => {
    server.action = () => json({ error: 'stale_version', row_version: 5 }, 409)
    const drawer = await openDrawer()
    fireEvent.click(await within(drawer).findByRole('button', { name: 'take' }))
    expect(await within(drawer).findByText('errors.stale_version')).toBeTruthy()
    const before = urls().filter((u) => u.endsWith(INC)).length
    fireEvent.click(within(drawer).getByRole('button', { name: 'refresh' }))
    await waitFor(() => expect(urls().filter((u) => u.endsWith(INC)).length).toBe(before + 1))
    expect(posts()).toHaveLength(1)
  })

  it('resolve needs an explanation', async () => {
    server.detail = () => json(detailBody({ status: 'in_progress' }, { take: false, resolve: true }))
    const drawer = await openDrawer()
    fireEvent.click(await within(drawer).findByRole('button', { name: 'resolve' }))
    const confirm = within(drawer).getByRole('button', { name: 'confirm' }) as HTMLButtonElement
    expect(confirm.disabled).toBe(true)
    fireEvent.change(within(drawer).getByLabelText('resolutionLabel'), { target: { value: 'Revisado con la agencia' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(posts()).toHaveLength(1))
    expect(posts()[0]).toMatchObject({ action: 'resolve', resolution: 'Revisado con la agencia' })
  })

  it('reopen needs reason AND evidence', async () => {
    server.detail = () => json(detailBody({ status: 'resolved' }, { take: false, reopen: true, evidence: false }))
    const drawer = await openDrawer()
    fireEvent.click(await within(drawer).findByRole('button', { name: 'reopen' }))
    const confirm = within(drawer).getByRole('button', { name: 'confirm' }) as HTMLButtonElement
    fireEvent.change(within(drawer).getByLabelText('reasonLabel'), { target: { value: 'Volvió a pasar' } })
    expect(confirm.disabled).toBe(true)
    fireEvent.change(within(drawer).getByLabelText('evidenceNote'), { target: { value: 'Cliente escribió' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(posts()).toHaveLength(1))
    expect(posts()[0]).toMatchObject({ action: 'reopen', reason: 'Volvió a pasar', evidence: [{ kind: 'note', note: 'Cliente escribió' }] })
  })

  it('pressing again after a network failure repeats the SAME request key', async () => {
    server.action = () => {
      throw new Error('offline')
    }
    const drawer = await openDrawer()
    fireEvent.click(await within(drawer).findByRole('button', { name: 'take' }))
    expect(await within(drawer).findByText('errors.network')).toBeTruthy()
    expect(posts()).toHaveLength(1)
    fireEvent.click(within(drawer).getByRole('button', { name: 'take' }))
    await waitFor(() => expect(posts()).toHaveLength(2))
    expect(posts()[1].request_key).toBe(posts()[0].request_key)
  })
})

describe('F3-UI-03 Shalom no-pickup review', () => {
  it('queries only AUD-10 through the existing account-scoped incidents route', async () => {
    render(<IncidentsWorkspace initialType="AUD-10" />)
    await screen.findByRole('table')
    expect(listUrls()[0]).toContain('type=AUD-10')
    expect(screen.queryByLabelText('typeFilter')).toBeNull()
    expect(screen.getByRole('link', { name: 'allIncidentsLink' }).getAttribute('href')).toBe('/logistics-audit')
    expect(posts()).toHaveLength(0)
    expect((screen.getByRole('button', { name: 'clearFilters' }) as HTMLButtonElement).disabled).toBe(true)
  })

  it('does not remove AUD-10 when the user clears filters', async () => {
    render(<IncidentsWorkspace initialType="AUD-10" />)
    await screen.findByRole('table')
    fireEvent.change(screen.getByLabelText('searchLabel'), { target: { value: 'd0000000' } })
    fireEvent.click(screen.getByRole('button', { name: 'search' }))
    await waitFor(() => expect(listUrls().some((u) => u.includes('q=d0000000'))).toBe(true))
    fireEvent.click(screen.getByRole('button', { name: 'clearFilters' }))
    await waitFor(() => expect(listUrls().length).toBeGreaterThanOrEqual(3))
    expect(listUrls().every((u) => u.includes('type=AUD-10'))).toBe(true)
  })
})
