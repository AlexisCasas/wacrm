// @vitest-environment jsdom
// Deep link /inbox?c=<id> ("Ver pedido" → "Abrir conversación"): the requested chat must open even when the list never contains it.
import { act, cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

const nav = vi.hoisted(() => ({ c: null as string | null, replace: vi.fn() }))
const db = vi.hoisted(() => ({
  rows: {} as Record<string, unknown>,
  lookups: [] as string[],
  hold: null as null | Promise<void>,
}))
const toastError = vi.hoisted(() => vi.fn())
const list = vi.hoisted(() => ({
  load: (() => {}) as (rows: unknown[]) => void,
  select: (() => {}) as (row: unknown) => void,
}))

vi.mock('next/navigation', () => ({
  useRouter: () => ({ replace: nav.replace }),
  useSearchParams: () => ({ get: () => nav.c }),
}))
vi.mock('next-intl', () => {
  const t = (key: string) => key
  return { useTranslations: () => t }
})
vi.mock('sonner', () => ({ toast: { error: toastError } }))
vi.mock('@/lib/supabase/client', () => ({
  createClient: () => ({
    from: (table: string) => {
      let id = ''
      const query = {
        select: () => query,
        update: () => query,
        eq: (column: string, value: string) => {
          if (column === 'id') id = value
          return query
        },
        maybeSingle: async () => {
          if (table !== 'conversations') return { data: null, error: null }
          db.lookups.push(id)
          if (db.hold) await db.hold
          return { data: db.rows[id] ?? null, error: null }
        },
        then: (resolve: (value: { error: null }) => void) => resolve({ error: null }),
      }
      return query
    },
  }),
}))
vi.mock('@/lib/inbox/conversations', () => ({
  INBOX_CONVERSATION_SELECT: '*',
  normalizeConversation: (row: unknown) => row,
}))
vi.mock('@/hooks/use-auth', () => ({ useAuth: () => ({ accountId: 'acc', profile: null, profileLoading: false }) }))
vi.mock('@/hooks/use-media-query', () => ({ useMediaQuery: () => false }))
vi.mock('@/hooks/use-handoff-conversation-guard', () => ({ useHandoffConversationGuard: () => {} }))
vi.mock('@/hooks/use-conversation-routing', () => ({ useRoutingStageEvents: () => {} }))
vi.mock('@/hooks/use-realtime', () => ({ useRealtime: () => ({ isConnected: true }) }))
vi.mock('@/hooks/use-inbox-resync', () => ({
  useInboxResync: () => ({ schedule: () => {}, flush: () => {} }),
  useInboxListResync: () => ({ token: 0, schedule: () => {}, scheduleIfStale: () => {}, flush: () => {}, markSynced: () => {} }),
}))
vi.mock('@/components/inbox/conversation-list', () => ({
  ConversationList: (props: { onConversationsLoaded: (rows: unknown[]) => void; onSelect: (row: unknown) => void }) => {
    list.load = props.onConversationsLoaded
    list.select = props.onSelect
    return null
  },
}))
vi.mock('@/components/inbox/message-thread', () => ({
  MessageThread: (props: { conversation: { id: string } | null; onBack: () => void }) => (
    <button data-testid="thread" onClick={props.onBack}>{props.conversation?.id ?? 'empty'}</button>
  ),
}))
vi.mock('@/components/inbox/global-incoming-call-alert', () => ({ GlobalIncomingCallAlert: () => null }))
vi.mock('@/components/inbox/operational-sidebar', () => ({ OperationalSidebar: () => null }))

import InboxPage from './page'

const chat = (id: string) => ({
  id,
  unread_count: 0,
  last_message_at: '2026-01-01T00:00:00Z',
  contact: { id: `contact-${id}` },
})
const open = () => screen.getByTestId('thread').textContent

beforeEach(() => {
  nav.c = null
  nav.replace.mockReset()
  toastError.mockReset()
  db.rows = { old: chat('old'), other: chat('other') }
  db.lookups = []
  db.hold = null
})
afterEach(cleanup)

describe('Inbox deep link', () => {
  it('opens a chat that is not in the loaded list page', async () => {
    nav.c = 'old'
    render(<InboxPage />)
    act(() => list.load([chat('recent')]))
    await waitFor(() => expect(open()).toBe('old'))
  })

  it('opens it before the list has loaded, and a later list load keeps it open', async () => {
    nav.c = 'old'
    render(<InboxPage />)
    await waitFor(() => expect(open()).toBe('old'))
    act(() => list.load([chat('recent')]))
    expect(open()).toBe('old')
  })

  it('opens each requested chat in consecutive navigations', async () => {
    nav.c = 'old'
    const view = render(<InboxPage />)
    await waitFor(() => expect(open()).toBe('old'))
    nav.c = 'other'
    view.rerender(<InboxPage />)
    await waitFor(() => expect(open()).toBe('other'))
  })

  it('reports a chat that does not exist and stays usable', async () => {
    nav.c = 'missing'
    render(<InboxPage />)
    act(() => list.load([chat('recent')]))
    await waitFor(() => expect(toastError).toHaveBeenCalledWith('conversationUnavailable'))
    expect(open()).toBe('empty')
    act(() => list.select(chat('recent')))
    expect(open()).toBe('recent')
  })

  it('does not override a chat the user picked while the lookup was still running', async () => {
    let release = () => {}
    db.hold = new Promise((resolve) => (release = resolve))
    nav.c = 'old'
    render(<InboxPage />)
    act(() => list.select(chat('recent')))
    await act(async () => release())
    expect(open()).toBe('recent')
  })

  it('does not look anything up for a manual selection', async () => {
    const view = render(<InboxPage />)
    act(() => list.load([chat('recent')]))
    act(() => list.select(chat('recent')))
    nav.c = 'recent' // what router.replace does
    view.rerender(<InboxPage />)
    expect(open()).toBe('recent')
    expect(db.lookups).toEqual([])
  })

  it('does not reopen the chat after going back to the list', async () => {
    nav.c = 'old'
    nav.replace.mockImplementation(() => (nav.c = null))
    const view = render(<InboxPage />)
    await waitFor(() => expect(open()).toBe('old'))
    fireEvent.click(screen.getByTestId('thread'))
    view.rerender(<InboxPage />)
    expect(open()).toBe('empty')
  })
})
