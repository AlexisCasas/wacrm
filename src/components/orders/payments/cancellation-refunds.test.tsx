// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }))
vi.mock('next-intl', () => {
  const t = Object.assign((key: string) => key, { has: () => true })
  return { useLocale: () => 'es', useTranslations: () => t }
})

import { CancellationRefunds } from './cancellation-refunds'

const ORDER = '11111111-1111-4111-8111-111111111111'
const summary = { can_record: true, can_void: false, blocked: null, paid: 100, planned: 100, recorded: 0, remaining: 100, refunds: [] }
const stub = (status: number, body: unknown) => {
  const f = vi.fn<(url: string, init?: RequestInit) => Promise<Response>>(async () => new Response(JSON.stringify(body), { status }))
  vi.stubGlobal('fetch', f)
  return f
}
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

describe('CancellationRefunds', () => {
  it('renders nothing while the feature is off', async () => {
    const f = stub(403, { error: 'feature_disabled' })
    const view = render(<CancellationRefunds orderId={ORDER} />)
    await waitFor(() => expect(f).toHaveBeenCalled())
    expect(view.container.innerHTML).toBe('')
  })

  it('gives no form while the decision is not yes, and says why', async () => {
    stub(200, { ...summary, can_record: false, blocked: 'decision_required', planned: 0, remaining: 0 })
    render(<CancellationRefunds orderId={ORDER} />)
    await screen.findByText('title')
    expect(screen.queryByRole('button', { name: 'record' })).toBeNull()
    expect(screen.getByText('blocked.decision_required')).toBeTruthy()
  })

  it('needs every field and a file, then sends them as multipart', async () => {
    const f = stub(200, summary)
    const view = render(<CancellationRefunds orderId={ORDER} />)
    const button = await screen.findByRole('button', { name: 'record' })
    expect((button as HTMLButtonElement).disabled).toBe(true)
    for (const [label, value] of [['field.amount', '40'], ['field.method', 'Yape'], ['field.operation_number', 'op-9'], ['field.refunded_on', '2026-12-01'], ['field.note', 'ok']]) {
      fireEvent.change(screen.getByLabelText(label), { target: { value } })
    }
    fireEvent.change(view.container.querySelector('input[type=file]')!, { target: { files: [new File(['x'], 'p.png', { type: 'image/png' })] } })
    fireEvent.click(button)
    await waitFor(() => expect(f.mock.calls.some(([, init]) => init?.method === 'POST')).toBe(true))
    const sent = f.mock.calls.find(([, init]) => init?.method === 'POST')![1]!.body as FormData
    expect([sent.get('amount'), sent.get('operation_number'), (sent.get('file') as File).name]).toEqual(['40', 'op-9', 'p.png'])
  })
})
