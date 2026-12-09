// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }))
vi.mock('next-intl', () => {
  const t = Object.assign((key: string) => key, { has: () => true })
  return { useLocale: () => 'es', useTranslations: () => t }
})
vi.mock('@/components/orders/payments/cancellation-refunds', () => ({ CancellationRefunds: () => null }))

import { AdvanceDecisionPanel } from './advance-decision-panel'

const ORDER = '11111111-1111-4111-8111-111111111111'
const detail = {
  advance: { order_id: ORDER, paid_confirmed: 50, refunded: 0, unconfirmed: 0, decision: null, planned_amount: null, version: 0 },
  history: [],
}
const stub = (status: number, body: unknown) => {
  const f = vi.fn<(url: string, init?: RequestInit) => Promise<Response>>(async () => new Response(JSON.stringify(body), { status }))
  vi.stubGlobal('fetch', f)
  return f
}
const type = (label: string, value: string) => fireEvent.change(screen.getByLabelText(label), { target: { value } })
const save = () => screen.getByRole('button', { name: 'save' }) as HTMLButtonElement
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

describe('AdvanceDecisionPanel', () => {
  it('renders nothing while the feature is off', async () => {
    const f = stub(403, { error: 'feature_disabled' })
    const view = render(<AdvanceDecisionPanel orderId={ORDER} />)
    await waitFor(() => expect(f).toHaveBeenCalled())
    expect(view.container.innerHTML).toBe('')
  })

  it('asks for the amount on yes and for the support on no, then sends the version it saw', async () => {
    const f = stub(200, detail)
    render(<AdvanceDecisionPanel orderId={ORDER} />)
    fireEvent.click(await screen.findByLabelText('choice.no'))
    type('field.reason', 'motivo')
    expect(save().disabled).toBe(true)
    type('field.supportRequired', 'condiciones')
    expect(save().disabled).toBe(false)
    fireEvent.click(screen.getByLabelText('choice.yes'))
    expect(save().disabled).toBe(true)
    type('field.amount', '20')
    fireEvent.click(save())
    await waitFor(() => expect(f.mock.calls.some(([, init]) => init?.method === 'POST')).toBe(true))
    const sent = JSON.parse(String(f.mock.calls.find(([, init]) => init?.method === 'POST')![1]!.body))
    expect(sent).toMatchObject({ decision: 'yes', planned_amount: '20', expected_version: 0, reason: 'motivo' })
  })

  it('says that "no" does not authorise keeping the money', async () => {
    stub(200, { ...detail, advance: { ...detail.advance, decision: 'no', version: 1 } })
    render(<AdvanceDecisionPanel orderId={ORDER} />)
    expect(await screen.findByText('retentionPending')).toBeTruthy()
  })
})
