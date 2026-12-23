// @vitest-environment jsdom
import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { api, notifyLogisticsChanged } from '@/components/orders/logistics/api'
import { FinalizeOrderButton } from './finalize-order-button'

vi.mock('@/components/orders/logistics/api', () => ({ api: vi.fn(), notifyLogisticsChanged: vi.fn() }))

const ORDER = '11111111-1111-4111-8111-111111111111'
const state = (over: Record<string, unknown> = {}) => ({ ok: true, status: 200, body: { closed: false, voucher_validated: true, cancelled: false, can_close: true, ...over } })

afterEach(() => { cleanup(); vi.clearAllMocks(); vi.restoreAllMocks() })

describe('Finalizar pedido button', () => {
  it('FIN-FIX-03: the server decides; without a validated voucher it is enabled, asks confirmation, then closes', async () => {
    let release: (v: unknown) => void = () => undefined
    vi.mocked(api).mockImplementation(((_p: string, init?: RequestInit) =>
      init?.method === 'POST' ? new Promise((r) => { release = r }) : Promise.resolve(state({ voucher_validated: false, can_close: true }))) as never)
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true)
    render(<FinalizeOrderButton orderId={ORDER} />)
    const button = await screen.findByRole('button', { name: 'Finalizar pedido' })
    expect(button).toBeEnabled()
    expect(screen.queryByText(/voucher/i)).not.toBeInTheDocument()
    fireEvent.click(button)
    expect(confirm).toHaveBeenCalledTimes(1)
    expect(String(confirm.mock.calls[0][0])).toMatch(/no registra pagos ni entrega física/)
    expect(vi.mocked(api).mock.calls.filter(([, init]) => init?.method === 'POST')).toHaveLength(1)
    release({ ok: true, status: 200, body: { closed: true, changed: true } })
    expect(await screen.findByRole('button', { name: 'Pedido finalizado' })).toBeDisabled()
  })

  it('does not enable the button on its own: can_close=false from the server stays disabled even with a validated voucher', async () => {
    vi.mocked(api).mockResolvedValue(state({ voucher_validated: true, can_close: false, reason: 'order_cancelled' }) as never)
    render(<FinalizeOrderButton orderId={ORDER} />)
    const button = await screen.findByRole('button', { name: 'Finalizar pedido' })
    expect(button).toBeDisabled()
    fireEvent.click(button)
    expect(vi.mocked(api).mock.calls.filter(([, init]) => init?.method === 'POST')).toHaveLength(0)
  })

  it('disables already delivered and cancelled orders with the server reason', async () => {
    for (const [reason, message] of [['already_delivered', 'El pedido ya figura como entregado.'], ['order_cancelled', 'El pedido está cancelado.']]) {
      vi.mocked(api).mockResolvedValue(state({ can_close: false, reason }) as never)
      const { unmount } = render(<FinalizeOrderButton orderId={ORDER} />)
      expect(await screen.findByRole('button', { name: 'Finalizar pedido' })).toBeDisabled()
      expect(screen.getByText(message)).toBeInTheDocument()
      unmount()
    }
  })

  it('renders nothing for a role without permission (Comercial) or without access', async () => {
    for (const status of [403, 404]) {
      vi.mocked(api).mockResolvedValue({ ok: false, status, body: { error: 'not_authorized' } } as never)
      const { container, unmount } = render(<FinalizeOrderButton orderId={ORDER} />)
      await waitFor(() => expect(api).toHaveBeenCalled())
      await waitFor(() => expect(container).toBeEmptyDOMElement())
      unmount()
      vi.mocked(api).mockClear()
    }
  })

  it('asks for confirmation; cancelling does nothing', async () => {
    vi.mocked(api).mockResolvedValue(state() as never)
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false)
    render(<FinalizeOrderButton orderId={ORDER} />)
    const button = await screen.findByRole('button', { name: 'Finalizar pedido' })
    expect(button).toBeEnabled()
    fireEvent.click(button)
    expect(confirm).toHaveBeenCalledTimes(1)
    expect(String(confirm.mock.calls[0][0])).toMatch(/volverá a Comercial/)
    expect(vi.mocked(api).mock.calls.filter(([, init]) => init?.method === 'POST')).toHaveLength(0)
  })

  it('a confirmed double click sends ONE request, then shows the closed state', async () => {
    let release: (v: unknown) => void = () => undefined
    vi.mocked(api).mockImplementation(((_p: string, init?: RequestInit) =>
      init?.method === 'POST' ? new Promise((r) => { release = r }) : Promise.resolve(state())) as never)
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    const onClosed = vi.fn()
    render(<FinalizeOrderButton orderId={ORDER} onClosed={onClosed} />)
    const button = await screen.findByRole('button', { name: 'Finalizar pedido' })
    fireEvent.click(button)
    fireEvent.click(button)
    expect(vi.mocked(api).mock.calls.filter(([, init]) => init?.method === 'POST')).toHaveLength(1)
    release({ ok: true, status: 200, body: { closed: true, changed: true } })
    expect(await screen.findByRole('button', { name: 'Pedido finalizado' })).toBeDisabled()
    expect(notifyLogisticsChanged).toHaveBeenCalledWith(ORDER)
    expect(onClosed).toHaveBeenCalledTimes(1)
  })

  it('shows a clear message when the server refuses at click time (e.g. delivered meanwhile)', async () => {
    vi.mocked(api).mockImplementation(((_p: string, init?: RequestInit) =>
      Promise.resolve(init?.method === 'POST' ? { ok: false, status: 409, body: { error: 'already_delivered' } } : state())) as never)
    vi.spyOn(window, 'confirm').mockReturnValue(true)
    render(<FinalizeOrderButton orderId={ORDER} />)
    fireEvent.click(await screen.findByRole('button', { name: 'Finalizar pedido' }))
    expect(await screen.findByRole('alert')).toHaveTextContent(/ya figura como entregado/)
  })
})

describe('offers follow-up', () => {
  it('announces the message in the confirmation, shows a failure and retries it', async () => {
    let followup = { status: 'failed', reason: 'flow_not_found' }
    vi.mocked(api).mockImplementation(((path: string, init?: RequestInit) => {
      if (init?.method === 'POST' && path.endsWith('/followup')) { followup = { status: 'sent', reason: '' }; return Promise.resolve({ ok: true, status: 200, body: {} }) }
      return Promise.resolve(state({ closed: true, can_close: false, followup_enabled: true, followup }))
    }) as never)
    render(<FinalizeOrderButton orderId={ORDER} />)
    expect(await screen.findByText(/no existe el flow/)).toBeInTheDocument()
    fireEvent.click(screen.getByRole('button', { name: 'Reintentar envío' }))
    expect(await screen.findByText('Ofertas Herramientas: enviado.')).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Reintentar envío' })).not.toBeInTheDocument()
  })

  it('says the flow will be sent only when the account uses it', async () => {
    vi.mocked(api).mockResolvedValue(state({ followup_enabled: true }) as never)
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(false)
    render(<FinalizeOrderButton orderId={ORDER} />)
    fireEvent.click(await screen.findByRole('button', { name: 'Finalizar pedido' }))
    expect(String(confirm.mock.calls[0][0])).toMatch(/se enviará el flow “Ofertas Herramientas”/)
  })
})

describe('placement', () => {
  const read = (p: string) => readFileSync(resolve(process.cwd(), p), 'utf8')

  it('is the LAST element of the scrollable content of the Logistica tab, after every existing section', () => {
    const src = read('src/components/inbox/logistics-sidebar.tsx')
    const at = (needle: string) => src.indexOf(needle)
    expect(at('<FinalizeOrderButton')).toBeGreaterThan(at('<InboxCarrierShipping'))
    expect(at('<FinalizeOrderButton')).toBeGreaterThan(at('<LogisticsPanel'))
    expect(at('<FinalizeOrderButton')).toBeGreaterThan(at('<LogisticsOrderEditor'))
    // nothing renders after it inside the scrollable area except the closing tags
    const after = src.slice(at('<FinalizeOrderButton')).replace(/<FinalizeOrderButton[\s\S]*?\/>/, '')
    expect(after).not.toMatch(/<[A-Z][A-Za-z]+[\s>/]/)
    // inside the scroll container, not in the fixed header
    expect(at('<FinalizeOrderButton')).toBeGreaterThan(at('overflow-y-auto'))
    expect(read('src/components/inbox/finalize-order-button.tsx')).not.toMatch(/\b(fixed|sticky|absolute|bottom-\d)\b/)
  })

  it('is mounted only by the Logistica sidebar (never Comercial, never the message list)', () => {
    for (const f of ['src/components/inbox/contact-sidebar.tsx', 'src/components/inbox/operational-sidebar.tsx', 'src/components/inbox/message-composer.tsx']) {
      expect(read(f)).not.toContain('FinalizeOrderButton')
    }
  })
})
