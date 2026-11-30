// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from 'vitest'
import { cleanup, render, screen, waitFor } from '@testing-library/react'

vi.mock('next-intl', () => ({ useTranslations: () => (k: string) => k }))
vi.mock('next/link', () => ({ default: ({ children, href }: { children: React.ReactNode; href: string }) => <a href={href}>{children}</a> }))
vi.mock('next/navigation', () => ({ usePathname: () => '/dashboard' }))
vi.mock('@/hooks/use-auth', () => ({
  useAuth: () => ({ user: { id: 'u1' }, accountId: 'acc-1', profile: { full_name: 'X' }, profileLoading: false, account: { name: 'X' }, accountRole: 'agent', signOut: vi.fn() }),
}))
vi.mock('@/hooks/use-total-unread', () => ({ useTotalUnread: () => 0 }))
vi.mock('@/hooks/use-unread-notifications', () => ({ useUnreadNotifications: () => 0 }))
vi.mock('@/hooks/use-audio-guide-enabled', () => ({ useAudioGuideEnabled: () => false }))

import { Sidebar } from './sidebar'

const hrefs = () => screen.getAllByRole('link').map((a) => a.getAttribute('href'))
const answer = (body: unknown, status = 200) =>
  vi.stubGlobal('fetch', vi.fn().mockImplementation(async (url: string) =>
    url.includes('/incidents/access') ? new Response(JSON.stringify(body), { status }) : new Response('{"allowed":false}')))

afterEach(() => {
  cleanup()
  vi.unstubAllGlobals()
})

describe('sidebar: Auditoría logística', () => {
  it('appears only on a clear yes, without touching the Inbox entry', async () => {
    answer({ inbox: true })
    render(<Sidebar />)
    await waitFor(() => expect(hrefs()).toContain('/logistics-audit'))
    expect(hrefs()).toContain('/inbox')
  })

  it.each([
    ['switch off', { inbox: false }, 200],
    ['a generic allowed answer', { allowed: true }, 200],
    ['server error', {}, 500],
    ['forbidden', {}, 403],
  ])('stays hidden: %s', async (_name, body, status) => {
    answer(body, status)
    render(<Sidebar />)
    await waitFor(() => expect(globalThis.fetch).toHaveBeenCalled())
    await new Promise((r) => setTimeout(r, 20))
    expect(hrefs()).not.toContain('/logistics-audit')
  })
})
