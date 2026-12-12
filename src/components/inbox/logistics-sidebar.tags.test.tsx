// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react'

// Logistics must manage EXISTING tags with the same shared section Commercial
// uses, without gaining the admin-only "create tag" action.

const h = vi.hoisted(() => ({
  auth: {} as Record<string, unknown>,
  catalog: [] as { id: string; name: string; color: string }[],
  add: vi.fn(),
  del: vi.fn(),
}))

vi.mock('next-intl', () => ({
  useLocale: () => 'es',
  useTranslations: () => (key: string, p?: Record<string, unknown>) =>
    p?.name ? `${key}:${p.name}` : key,
}))
vi.mock('sonner', () => ({ toast: { success: vi.fn(), error: vi.fn(), info: vi.fn() } }))
vi.mock('@/hooks/use-auth', () => ({ useAuth: () => h.auth }))
vi.mock('@/hooks/use-conversation-routing', () => ({ useConversationRouting: () => ({ state: null, refresh: vi.fn() }) }))
vi.mock('@/components/inbox/contact-sidebar', () => ({ ContactSidebar: () => <div data-testid="commercial-panel" /> }))
vi.mock('@/components/inbox/logistics-order-editor', () => ({ LogisticsOrderEditor: () => null }))
vi.mock('@/components/orders/logistics/logistics-panel', () => ({ LogisticsPanel: () => null }))
vi.mock('@/components/orders/shalom/shalom-section', () => ({ ShalomSection: () => null }))
vi.mock('@/lib/supabase/client', () => ({
  createClient: () => ({
    from: () => {
      const b = { select: () => b, order: () => Promise.resolve({ data: h.catalog, error: null }) }
      return b
    },
  }),
}))
vi.mock('@/lib/contacts/tag-api', () => ({
  addContactTag: h.add,
  deleteContactTag: h.del,
  createTag: vi.fn(),
  TagApiError: class extends Error {},
}))

import { OperationalSidebar } from './operational-sidebar'
import type { Contact } from '@/types'

const tag = (id: string, name: string) => ({ id, name, color: '#3b82f6', account_id: 'a', user_id: 'u', created_at: '2026-01-01T00:00:00Z' })
const contact = (tags: ReturnType<typeof tag>[] = []) =>
  ({ id: 'c1', user_id: 'u', account_id: 'a', phone: '+51999', name: 'Ana', created_at: '', updated_at: '', tags }) as unknown as Contact

function mount(c: Contact | null, onTagsChanged = vi.fn()) {
  vi.stubGlobal('fetch', vi.fn(async () => new Response(JSON.stringify({ orders: [] }), { status: 200 })))
  render(<OperationalSidebar contact={c} conversationId="33333333-3333-4333-8333-333333333333" onTagsChanged={onTagsChanged} onTagCreated={() => {}} onContactUpdated={() => {}} />)
  return onTagsChanged
}

beforeEach(() => {
  h.auth = { accountId: 'a', canSendMessages: true, canEditSettings: false, profile: { operational_role: 'logistics' } }
  h.catalog = [tag('t1', 'Pagado'), tag('t2', 'Urgente')]
  h.add.mockReset().mockResolvedValue(undefined)
  h.del.mockReset().mockResolvedValue(undefined)
})
afterEach(() => { cleanup(); vi.unstubAllGlobals() })

describe('Logistics sidebar: tags', () => {
  it('shows the tag section with the contact tags and the + button', async () => {
    mount(contact([tag('t1', 'Pagado')]))
    expect(await screen.findByText('tags')).toBeTruthy()
    expect(screen.getByText('Pagado')).toBeTruthy()
    expect(screen.getByLabelText('addTagAria')).toBeTruthy()
  })

  it('assigns an existing tag through the shared API and reports it upward', async () => {
    const changed = mount(contact())
    fireEvent.click(await screen.findByLabelText('addTagAria'))
    fireEvent.click(await screen.findByText('Urgente'))
    await waitFor(() => expect(h.add).toHaveBeenCalledWith('c1', 't2'))
    expect(changed).toHaveBeenCalledWith('c1', [expect.objectContaining({ id: 't2' })])
  })

  it('removes an assigned tag', async () => {
    const changed = mount(contact([tag('t1', 'Pagado')]))
    fireEvent.click(await screen.findByLabelText('removeTagAria:Pagado'))
    await waitFor(() => expect(h.del).toHaveBeenCalledWith('c1', 't1'))
    expect(changed).toHaveBeenCalledWith('c1', [])
  })

  it('does not offer creating tag definitions to a non-admin logistics user', async () => {
    mount(contact())
    fireEvent.click(await screen.findByLabelText('addTagAria'))
    await screen.findByText('Urgente')
    expect(screen.queryByText('createTagButton')).toBeNull()
  })

  it('a viewer sees tags but gets no + / remove controls', async () => {
    h.auth = { ...h.auth, canSendMessages: false }
    mount(contact([tag('t1', 'Pagado')]))
    expect(await screen.findByText('Pagado')).toBeTruthy()
    expect(screen.queryByLabelText('addTagAria')).toBeNull()
    expect(screen.queryByLabelText('removeTagAria:Pagado')).toBeNull()
  })

  it('renders no tag section without a selected contact', async () => {
    mount(null)
    await waitFor(() => expect(screen.queryByText('tags')).toBeNull())
  })
})
