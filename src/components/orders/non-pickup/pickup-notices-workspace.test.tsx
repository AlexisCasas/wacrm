// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { NextIntlClientProvider } from 'next-intl'
import { afterEach, describe, expect, it, vi } from 'vitest'

import es from '../../../../messages/es.json'
import { PickupNoticesWorkspace } from './pickup-notices-workspace'

vi.mock('@/hooks/use-auth', () => ({ useAuth: () => ({ accountRole: 'agent' }) }))

const notice = (over: Record<string, unknown>) => ({
  id: 'n1', order_id: '11111111-1111-4111-8111-111111111111', kind: 'd12_customer', status: 'blocked', reason: 'decision_pending', blockers: ['decision_pending', 'send_disabled'],
  retryable: false, attempt: 0, customer_name: 'Cliente Sintetico', recipient_masked: '*** 1234', guide_masked: '***45678', arrival_date: '2026-07-02', due_date: '2026-07-14',
  template_name: null, template_language: null, variables: null, next_attempt_at: null, updated_at: '2026-07-14T14:00:00Z', delivery: null, delivery_error: null, ...over,
})
const overview = (notices: unknown[]) => ({
  notify_from: '2026-07-01T00:00:00Z', account_send_enabled: false, server_send_enabled: false, truncated: false, advisor: [], notices,
  policies: [{ kind: 'd12_customer', decision: 'undecided', template_name: null, template_language: null, template_params: null, template_status: null, template_category: null, template_problem: 'template_not_configured' }],
})

function mount(responses: (url: string, init?: RequestInit) => { status: number; body: unknown }) {
  const fetchMock = vi.fn(async (url: string, init?: RequestInit) => {
    const r = responses(url, init)
    return new Response(JSON.stringify(r.body), { status: r.status })
  })
  vi.stubGlobal('fetch', fetchMock)
  render(
    <NextIntlClientProvider locale="es" messages={es}>
      <PickupNoticesWorkspace />
    </NextIntlClientProvider>,
  )
  return fetchMock
}

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

describe('pickup reminders screen', () => {
  it('says sending is off, lists why each one is blocked and offers no way to send', async () => {
    mount(() => ({ status: 200, body: overview([notice({})]) }))
    expect(await screen.findByText(/Envío real desactivado/)).toBeTruthy()
    expect(screen.getByText('Falta aprobar este aviso; Envío desactivado en la cuenta')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /enviar|aprobar|activar/i })).toBeNull()
    expect(screen.queryByRole('button', { name: 'Reintentar' })).toBeNull()
  })

  it('offers retry only for a transient failure, and sends it as JSON', async () => {
    const fetchMock = mount((url) =>
      url.endsWith('/actions')
        ? { status: 200, body: { status: 'pending' } }
        : { status: 200, body: overview([notice({ status: 'failed', retryable: true, blockers: [], reason: 'meta_rate_limited' }), notice({ id: 'n2', kind: 'd16_customer', status: 'failed', retryable: false, blockers: [], reason: 'meta_rejected' })]) },
    )
    const retry = await screen.findAllByRole('button', { name: 'Reintentar' })
    expect(retry).toHaveLength(1)
    fireEvent.click(retry[0])
    await waitFor(() => expect(fetchMock.mock.calls.some(([u]) => String(u).endsWith('/n1/actions'))).toBe(true))
    const [, init] = fetchMock.mock.calls.find(([u]) => String(u).endsWith('/n1/actions'))!
    expect(init).toMatchObject({ method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{"action":"retry"}' })
  })

  it('shows delivery from Meta apart from the send', async () => {
    mount(() => ({ status: 200, body: overview([notice({ status: 'sent', blockers: [], reason: null, delivery: 'read' })]) }))
    expect(await screen.findByText('Leído')).toBeTruthy()
  })

  it('a disabled account sees only the notice', async () => {
    mount(() => ({ status: 403, body: { error: 'feature_disabled' } }))
    expect(await screen.findByRole('alert')).toBeTruthy()
    expect(screen.queryByRole('button', { name: 'Preparar avisos' })).toBeNull()
  })
})
