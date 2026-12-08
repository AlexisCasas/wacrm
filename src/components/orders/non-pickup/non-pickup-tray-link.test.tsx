// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'

vi.mock('next-intl', () => ({ useTranslations: () => (key: string) => key }))

import { NonPickupTrayLink } from './non-pickup-tray-link'

afterEach(() => { cleanup(); vi.unstubAllGlobals() })

describe('NonPickupTrayLink', () => {
  it.each([403, 404, 500])('shows nothing when the server answers %i', async (status) => {
    const fetcher = vi.fn(async () => new Response('{}', { status }))
    vi.stubGlobal('fetch', fetcher)
    const view = render(<NonPickupTrayLink />)
    await waitFor(() => expect(fetcher).toHaveBeenCalled())
    expect(view.container.innerHTML).toBe('')
  })

  it('shows nothing when the request fails', async () => {
    const fetcher = vi.fn(async () => { throw new Error('offline') })
    vi.stubGlobal('fetch', fetcher)
    const view = render(<NonPickupTrayLink />)
    await waitFor(() => expect(fetcher).toHaveBeenCalled())
    expect(view.container.innerHTML).toBe('')
  })

  it('links to the tray when the server accepts the person', async () => {
    vi.stubGlobal('fetch', vi.fn(async () => new Response('{"assignees":[]}', { status: 200 })))
    render(<NonPickupTrayLink />)
    expect((await screen.findByRole('link')).getAttribute('href')).toBe('/logistics-audit/non-pickup-aging')
  })
})
