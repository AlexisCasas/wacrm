import { describe, expect, it, vi } from 'vitest'

import { ForbiddenError } from '@/lib/auth/account'
import { GET } from './route'

const h = vi.hoisted(() => ({ access: vi.fn(), filters: [] as Array<[string, string, unknown]>, photo: null as unknown, download: vi.fn() }))
vi.mock('@/lib/auth/account', async (original) => ({ ...(await original<object>()), getCurrentAccount: async () => ({ accountId: 'acc', userId: 'u', supabase: {} }) }))
vi.mock('@/lib/conversations/operational-access', () => ({ assertConversationOperationalAccess: h.access }))
vi.mock('@/lib/flows/admin-client', () => ({
  supabaseAdmin: () => ({
    from: (table: string) => {
      const q = {
        select: () => q,
        eq: (column: string, value: unknown) => (h.filters.push([table, column, value]), q),
        maybeSingle: async () => ({ data: table === 'order_packaging_photos' ? h.photo : { conversation_id: 'cv' } }),
      }
      return q
    },
    storage: { from: () => ({ download: h.download }) },
  }),
}))

const get = () => GET(new Request('http://x'), { params: Promise.resolve({ photoId: '11111111-1111-4111-8111-111111111111' }) })

describe('GET a parcel photo', () => {
  it('serves it only inside the account and to who may work the chat', async () => {
    h.photo = { order_id: 'o', storage_path: 'account-acc/x.png', mime_type: 'image/png' }
    h.download.mockResolvedValue({ data: new Blob([new Uint8Array([1, 2, 3])]), error: null })
    const ok = await get()
    expect(ok.status).toBe(200)
    expect(ok.headers.get('content-type')).toBe('image/png')
    expect(h.filters).toContainEqual(['order_packaging_photos', 'account_id', 'acc'])
    h.download.mockClear()
    h.access.mockRejectedValueOnce(new ForbiddenError('no'))
    expect((await get()).status).toBe(403)
    h.photo = null
    expect((await get()).status).toBe(404)
    expect(h.download).not.toHaveBeenCalled()
  })
})
