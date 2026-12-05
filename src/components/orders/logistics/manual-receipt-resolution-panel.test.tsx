// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { api, notifyLogisticsChanged } from '@/components/orders/logistics/api'
import { ManualReceiptResolutionPanel } from './manual-receipt-resolution-panel'

vi.mock('@/components/orders/logistics/api', () => ({
  api: vi.fn(),
  notifyLogisticsChanged: vi.fn(),
}))

const ORDER = '11111111-1111-4111-8111-111111111111'
const DOC = '22222222-2222-4222-8222-222222222222'
const DISPATCH = '33333333-3333-4333-8333-333333333333'

const dispatch = (over: Record<string, unknown> = {}) => ({
  dispatch_id: DISPATCH, status: 'uncertain', error_code: 'meta_unreachable', resolution: null, wamid: null,
  claimed_at: '2026-12-05T10:00:00Z', sending_at: '2026-12-05T10:00:01Z', finished_at: '2026-12-05T10:00:30Z', resolved_at: null,
  actor_name: 'Logística QA', resolved_by_name: null,
  evidence: { age_seconds: 1800, provider_accepted: false, candidate_count: 0, live_candidate_count: 0, wamid_matched: false },
  can_flag_interrupted: false, can_cancel_claim: false, can_resolve: true, history: [], ...over,
})
const review = (dispatches = [dispatch()]) => ({ ok: true, status: 200, body: { document: { original_filename: 'boleta.pdf' }, dispatches } })

afterEach(() => { cleanup(); vi.clearAllMocks() })

describe('Supervisor resolution panel', () => {
  it('tells a non-Supervisor to call one and offers no action', async () => {
    vi.mocked(api).mockResolvedValue({ ok: false, status: 403, body: { error: 'not_authorized' } } as never)
    render(<ManualReceiptResolutionPanel orderId={ORDER} documentId={DOC} />)
    expect(await screen.findByText(/Avisa a un Supervisor/)).toBeInTheDocument()
    expect(screen.queryByRole('button')).not.toBeInTheDocument()
  })

  it('renders nothing while the server flags are off (API 403 not enabled) or the order is not visible', async () => {
    vi.mocked(api).mockResolvedValue({ ok: false, status: 403, body: { error: 'manual_receipt_resolution_not_enabled' } } as never)
    const { container } = render(<ManualReceiptResolutionPanel orderId={ORDER} documentId={DOC} />)
    await waitFor(() => expect(api).toHaveBeenCalled())
    await waitFor(() => expect(container).toBeEmptyDOMElement())
  })

  it('shows state, actor and evidence, requires a reason and the attestation, and submits a double click once', async () => {
    let release: (v: unknown) => void = () => undefined
    vi.mocked(api).mockImplementation(((path: string, init?: RequestInit) => {
      if (init?.method === 'POST') return new Promise((resolve) => { release = resolve })
      void path
      return Promise.resolve(review())
    }) as never)
    render(<ManualReceiptResolutionPanel orderId={ORDER} documentId={DOC} />)
    expect(await screen.findByText(/Incierto: no se sabe si llegó/)).toBeInTheDocument()
    expect(screen.getByText(/Logística QA/)).toBeInTheDocument()
    expect(screen.getByText(/sin rastro del mensaje/)).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Confirmar no enviado' }))
    const confirm = screen.getByRole('button', { name: 'Confirmar' })
    fireEvent.click(confirm)
    expect(screen.getByRole('status')).toHaveTextContent(/al menos 10 caracteres/)
    fireEvent.change(screen.getByLabelText(/Motivo/), { target: { value: 'Verificado en la conversación' } })
    fireEvent.click(confirm)
    expect(screen.getByRole('status')).toHaveTextContent(/Confirma que revisaste/)
    expect(vi.mocked(api).mock.calls.filter(([, init]) => init?.method === 'POST')).toHaveLength(0)
    fireEvent.click(screen.getByRole('checkbox'))
    fireEvent.click(confirm)
    fireEvent.click(confirm)
    const posts = vi.mocked(api).mock.calls.filter(([, init]) => init?.method === 'POST')
    expect(posts).toHaveLength(1)
    expect(String(posts[0][0])).toContain('/resolve')
    expect(JSON.parse(String(posts[0][1]?.body))).toEqual({
      dispatch_id: DISPATCH, reason: 'Verificado en la conversación', resolution: 'confirmed_not_sent', confirmed_checked: true,
    })
    release({ ok: true, status: 200, body: { changed: true, status: 'failed' } })
    await waitFor(() => expect(notifyLogisticsChanged).toHaveBeenCalledWith(ORDER))
    expect(screen.getByRole('status')).toHaveTextContent(/No se envió ningún mensaje/)
  })

  it('"confirmed sent" needs the wamid, and the wait time of a refused "not sent" is explained', async () => {
    vi.mocked(api).mockImplementation(((_path: string, init?: RequestInit) =>
      Promise.resolve(init?.method === 'POST'
        ? { ok: false, status: 409, body: { error: 'too_recent', wait_seconds: 300 } }
        : review())) as never)
    render(<ManualReceiptResolutionPanel orderId={ORDER} documentId={DOC} />)
    fireEvent.click(await screen.findByRole('button', { name: 'Confirmar enviado' }))
    fireEvent.change(screen.getByLabelText(/Motivo/), { target: { value: 'Visto en la conversación' } })
    fireEvent.click(screen.getByRole('checkbox'))
    fireEvent.click(screen.getByRole('button', { name: 'Confirmar' }))
    expect(screen.getByRole('status')).toHaveTextContent(/identificador \(wamid\)/)
    fireEvent.click(screen.getByRole('button', { name: 'Cancelar' }))
    fireEvent.click(screen.getByRole('button', { name: 'Confirmar no enviado' }))
    fireEvent.change(screen.getByLabelText(/Motivo/), { target: { value: 'Verificado en la conversación' } })
    fireEvent.click(screen.getByRole('checkbox'))
    fireEvent.click(screen.getByRole('button', { name: 'Confirmar' }))
    await waitFor(() => expect(screen.getByRole('status')).toHaveTextContent(/demasiado reciente.*5 min/))
  })

  it('offers only the review actions the server allows and never a send action', async () => {
    vi.mocked(api).mockResolvedValue(review([dispatch({ status: 'sending', can_resolve: false, can_flag_interrupted: true })]) as never)
    render(<ManualReceiptResolutionPanel orderId={ORDER} documentId={DOC} />)
    expect(await screen.findByRole('button', { name: 'Marcar como interrumpido' })).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /Confirmar enviado|Confirmar no enviado/ })).not.toBeInTheDocument()
    expect(screen.queryByRole('button', { name: /reenviar|enviar boleta/i })).not.toBeInTheDocument()
    expect(vi.mocked(api).mock.calls.every(([path]) => !String(path).endsWith('/send'))).toBe(true)
  })
})
