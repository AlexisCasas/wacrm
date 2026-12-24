// @vitest-environment jsdom
import { afterAll, afterEach, beforeAll, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

import { ScheduledMessagesSection } from './scheduled-messages-section'

const zone = process.env.TZ
beforeAll(() => { process.env.TZ = 'Asia/Tokyo' })
afterAll(() => { process.env.TZ = zone })
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

const message = (over: Record<string, unknown> = {}) => ({
  id: 'm1', kind: 'text', body: 'Hola', voice: false, audio_available: false, send_at: '2027-01-10T15:00:00.000Z', status: 'scheduled',
  reason: null, failure_detail: null, version: 1, created_by_name: 'Vendedora', ...over,
})
const payload = (over: Record<string, unknown> = {}) => ({ enabled: true, messages: [message()], blocked: null, window_closes_at: null, order_cancelled: false, ...over })

function stub(body: unknown, status = 200) {
  const fetchMock = vi.fn(async (_url: string, init?: RequestInit) => new Response(JSON.stringify(init?.method ? { id: 'm2' } : body), { status: init?.method ? 201 : status }))
  vi.stubGlobal('fetch', fetchMock)
  return fetchMock
}
const mount = () => render(<ScheduledMessagesSection orderId="o1" />)

describe('ScheduledMessagesSection', () => {
  it('captures and shows Lima time with the browser in another zone', async () => {
    const fetchMock = stub(payload())
    mount()
    expect(await screen.findByText(/10:00/)).toBeTruthy()
    fireEvent.click(screen.getByText('Programar mensaje'))
    fireEvent.change(screen.getByLabelText('Mensaje'), { target: { value: 'Te escribo' } })
    fireEvent.change(screen.getByLabelText('Fecha y hora (Lima)'), { target: { value: '2027-01-11T09:30' } })
    expect(screen.getByText(/Se enviará el .*09:30.*hora de Lima/)).toBeTruthy()
    expect(screen.getByText(/ventana de 24 horas/)).toBeTruthy()
    fireEvent.click(screen.getByText('Programar'))
    await waitFor(() => expect(fetchMock.mock.calls.some(([, init]) => init?.method === 'POST')).toBe(true))
    const form = fetchMock.mock.calls.find(([, init]) => init?.method === 'POST')![1]!.body as FormData
    expect(form.get('send_at')).toBe('2027-01-11T14:30:00.000Z')
    expect(form.get('body')).toBe('Te escribo')
  })

  it('offers edit and cancel only while scheduled, and cancels on confirmation', async () => {
    const fetchMock = stub(payload({ messages: [message(), message({ id: 'm3', status: 'not_sent', reason: 'window_closed' })] }))
    vi.stubGlobal('confirm', () => true)
    mount()
    expect(await screen.findByText('Ventana de WhatsApp cerrada')).toBeTruthy()
    expect(screen.getByText('Programado')).toBeTruthy()
    expect(screen.getByText('No enviado')).toBeTruthy()
    expect(screen.getAllByText('Editar')).toHaveLength(1)
    fireEvent.click(screen.getByText('Cancelar mensaje'))
    await waitFor(() => expect(fetchMock.mock.calls.some(([url, init]) => init?.method === 'DELETE' && url.endsWith('/m1'))).toBe(true))
  })

  it('schedules from a chat that has no order', async () => {
    const fetchMock = stub(payload({ messages: [] }))
    render(<ScheduledMessagesSection conversationId="c1" />)
    fireEvent.click(await screen.findByText('Programar mensaje'))
    expect(fetchMock.mock.calls[0][0]).toMatch(/\?conversation_id=c1$/)
    fireEvent.change(screen.getByLabelText('Mensaje'), { target: { value: 'Te escribo' } })
    fireEvent.change(screen.getByLabelText('Fecha y hora (Lima)'), { target: { value: '2027-01-11T09:30' } })
    fireEvent.click(screen.getByText('Programar'))
    await waitFor(() => expect(fetchMock.mock.calls.some(([, init]) => init?.method === 'POST')).toBe(true))
    const form = fetchMock.mock.calls.find(([, init]) => init?.method === 'POST')![1]!.body as FormData
    expect(form.get('conversation_id')).toBe('c1')
    expect(form.get('order_id')).toBeNull()
  })

  it('explains why a contact cannot be scheduled', async () => {
    stub(payload({ messages: [], blocked: 'recipient_without_phone' }))
    mount()
    expect(await screen.findByText(/no tiene un teléfono válido/)).toBeTruthy()
    expect(screen.queryByText('Programar mensaje')).toBeNull()
  })

  it('plays the chosen audio before saving and drops the size error once a valid file is chosen', async () => {
    const revoke = vi.fn()
    let created = 0
    vi.stubGlobal('URL', Object.assign(class extends URL {}, { createObjectURL: () => `blob:qa/${++created}`, revokeObjectURL: revoke }))
    stub(payload({ messages: [] }))
    const view = mount()
    fireEvent.click(await screen.findByText('Programar mensaje'))
    fireEvent.click(screen.getByLabelText('Audio'))
    const choose = (file: File) => fireEvent.change(screen.getByLabelText('Archivo de audio'), { target: { files: [file] } })
    const big = new File(['x'], 'grande.mp3')
    Object.defineProperty(big, 'size', { value: 8 * 1024 * 1024 + 1 })
    choose(big)
    expect(screen.getByText('El audio supera los 8 MB.')).toBeTruthy()
    expect(screen.queryByLabelText('Escuchar antes de guardar')).toBeNull()

    choose(new File(['a'], 'uno.mp3'))
    expect(screen.queryByText('El audio supera los 8 MB.')).toBeNull()
    expect(screen.getByLabelText('Escuchar antes de guardar').getAttribute('src')).toBe('blob:qa/1')
    choose(new File(['b'], 'dos.mp3'))
    expect(screen.getByLabelText('Escuchar antes de guardar').getAttribute('src')).toBe('blob:qa/2')
    expect(revoke).toHaveBeenCalledWith('blob:qa/1')
    view.unmount()
    expect(revoke).toHaveBeenCalledWith('blob:qa/2')
  })

  it.each([[{ error: 'forbidden' }, 403], [payload({ enabled: false, messages: [] }), 200], [{}, 200]])('shows nothing without access or while off', async (body, status) => {
    const fetchMock = stub(body, status)
    const { container } = mount()
    await waitFor(() => expect(fetchMock).toHaveBeenCalled())
    await new Promise((r) => setTimeout(r, 0))
    expect(container.textContent).toBe('')
  })
})
