// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, describe, expect, it, vi } from 'vitest'

import { NonPickupAgeWorkspace } from './non-pickup-age-workspace'

vi.mock('next-intl', () => ({ useTranslations: () => (key: string) => key }))

const row = {
  row_id: '11111111-2222-4333-8444-555555555555', order_id: '22222222-2222-4333-8444-555555555555',
  case_id: '11111111-2222-4333-8444-555555555555', row_version: 3, management_status: 'in_review', assigned_name: null,
  carrier: 'shalom', customer_name: 'Cliente Uno', product: 'Producto', destination: 'Agencia Cusco', guide_masked: '***45',
  arrival_date: '2026-11-01', days_since_arrival: 35, age_bucket: 'abandonment_review', situation: 'eligible',
}

function server(overrides: Partial<typeof row> = {}, area: 'logistics' | 'supervisor' = 'logistics') {
  const posts: Array<{ url: string; body: BodyInit | null | undefined }> = []
  const fetcher = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
    const url = String(input)
    if (init?.method === 'POST') {
      posts.push({ url, body: init.body })
      return new Response('{}', { status: 200 })
    }
    if (url.startsWith('/api/orders/non-pickup/assignees')) {
      return Response.json({ assignees: [{ user_id: '33333333-2222-4333-8444-555555555555', name: 'Compañera' }] })
    }
    return Response.json({ cases: [{ ...row, ...overrides }], next_cursor: null, viewer_area: area })
  })
  vi.stubGlobal('fetch', fetcher)
  return { posts, fetcher }
}

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

describe('F3-02 non-pickup tray', () => {
  it('shows the age label and the management state together', async () => {
    server({ management_status: 'offered' })
    render(<NonPickupAgeWorkspace />)
    expect(await screen.findByText('Cliente Uno')).toBeTruthy()
    expect(screen.getAllByText('En abandono').length).toBeGreaterThan(0)
    expect(screen.getAllByText('Ofertado').length).toBeGreaterThan(0)
  })

  it('refers a case only after a colleague and a reason are chosen', async () => {
    const { posts } = server()
    render(<NonPickupAgeWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: 'Gestionar' }))
    fireEvent.change(screen.getByLabelText('Acción de seguimiento'), { target: { value: 'refer' } })
    fireEvent.change(screen.getByLabelText('Motivo'), { target: { value: 'Turno de tarde' } })
    const confirm = screen.getByRole('button', { name: 'Confirmar' }) as HTMLButtonElement
    expect(confirm.disabled).toBe(true)
    fireEvent.change(screen.getByLabelText('Compañero'), { target: { value: '33333333-2222-4333-8444-555555555555' } })
    fireEvent.click(confirm)
    await waitFor(() => expect(posts).toHaveLength(1))
    expect(posts[0].url).toBe(`/api/orders/non-pickup/${row.case_id}/actions`)
    expect(JSON.parse(String(posts[0].body))).toMatchObject({
      action: 'refer', expected_version: 3, assignee_user_id: '33333333-2222-4333-8444-555555555555', reason: 'Turno de tarde',
    })
  })

  it('requires a file to confirm the physical return and sends it as multipart', async () => {
    const { posts } = server({ management_status: 'in_return' })
    render(<NonPickupAgeWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: 'Gestionar' }))
    fireEvent.change(screen.getByLabelText('Motivo'), { target: { value: 'Llegó al almacén' } })
    const confirm = screen.getByRole('button', { name: 'Confirmar' }) as HTMLButtonElement
    expect(confirm.disabled).toBe(true)
    fireEvent.change(screen.getByLabelText('Evidencia del retorno'), {
      target: { files: [new File(['x'], 'foto.jpg', { type: 'image/jpeg' })] },
    })
    fireEvent.click(confirm)
    await waitFor(() => expect(posts).toHaveLength(1))
    expect(posts[0].url).toBe(`/api/orders/non-pickup/${row.case_id}/confirm-return`)
    expect((posts[0].body as FormData).get('condition')).toBe('intact')
  })

  it('offers no action on a solved case to Logistics, and reopening to a Supervisor', async () => {
    server({ management_status: 'resolved' })
    render(<NonPickupAgeWorkspace />)
    await screen.findByText('Cliente Uno')
    expect(screen.queryByRole('button', { name: 'Gestionar' })).toBeNull()
    cleanup()
    server({ management_status: 'resolved' }, 'supervisor')
    render(<NonPickupAgeWorkspace />)
    fireEvent.click(await screen.findByRole('button', { name: 'Gestionar' }))
    expect((screen.getByLabelText('Acción de seguimiento') as HTMLSelectElement).value).toBe('reopen')
  })
})
