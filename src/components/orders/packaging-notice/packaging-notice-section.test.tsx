// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { NextIntlClientProvider } from 'next-intl'
import { afterEach, describe, expect, it, vi } from 'vitest'

import es from '../../../../messages/es.json'
import { PackagingNoticeSection } from './packaging-notice-section'

const view = {
  visible: true,
  refusal: null,
  template_problem: null,
  can_upload: true,
  can_send: true,
  photo: { url: 'https://signed', uploaded_by_name: 'Luz', created_at: '2026-12-23T12:00:00Z' },
  attempts: [],
}
const json = (body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: { 'content-type': 'application/json' } })
const mount = () =>
  render(
    <NextIntlClientProvider locale="es" messages={es} timeZone="America/Lima">
      <PackagingNoticeSection orderId="o1" revision="" />
    </NextIntlClientProvider>,
  )

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

describe('PackagingNoticeSection', () => {
  it('renders nothing for an order outside the feature', async () => {
    const fetchMock = vi.fn(async () => json({ visible: false }))
    vi.stubGlobal('fetch', fetchMock)
    const { container } = mount()
    await waitFor(() => expect(fetchMock).toHaveBeenCalled())
    expect(container.innerHTML).toBe('')
  })

  it('sends once on a double click', async () => {
    const fetchMock = vi.fn(async (_url: string, init?: RequestInit) => (init?.method === 'POST' ? json({ status: 'accepted' }) : json(view)))
    vi.stubGlobal('fetch', fetchMock)
    mount()
    const button = await screen.findByRole('button', { name: 'Enviar al cliente' })
    fireEvent.click(button)
    fireEvent.click(button)
    await waitFor(() => expect(fetchMock.mock.calls.filter(([, i]) => i?.method === 'POST')).toHaveLength(1))
  })

  it('tells accepted apart from delivered and offers no send', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => json({ ...view, can_send: false, can_upload: false, attempts: [
      { id: 'n1', attempt: 1, state: 'accepted', error_code: null, actor_name: 'Luz', resolved_by_name: null, created_at: '2026-12-23T12:00:00Z' },
    ] })))
    mount()
    expect(await screen.findByText('Aceptado · entrega pendiente')).toBeTruthy()
    expect(screen.queryByRole('button', { name: /Enviar|Reintentar/ })).toBeNull()
  })

  it('asks a person to settle an uncertain send and says why the template blocks', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => json({ ...view, can_send: false, template_problem: 'template_not_approved', attempts: [
      { id: 'n1', attempt: 1, state: 'uncertain', error_code: 'send_interrupted', actor_name: 'Luz', resolved_by_name: null, created_at: '2026-12-23T12:00:00Z' },
    ] })))
    mount()
    expect(await screen.findByRole('button', { name: 'No llegó' })).toBeTruthy()
    expect(screen.getByText('La plantilla de embalaje aún no está aprobada.')).toBeTruthy()
  })
})
