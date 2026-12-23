import { describe, expect, it, vi } from 'vitest'

import { sendMessageToConversation } from '@/lib/whatsapp/send-message'

// An optional notice (the packaging photo) must not count as "someone attended this chat": unread counter, «needs attention» note and running flows
// stay as they were. Only the last message moves.

const pause = vi.hoisted(() => vi.fn(async () => null))
const media = vi.hoisted(() => vi.fn(async () => ({ messageId: 'wamid.media' })))
vi.mock('@/lib/flows/followup-roles', async (original) => ({ ...(await original<object>()), pauseRunsForSellerMessage: pause }))
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => ({}) }))
vi.mock('@/lib/manychat/api', async (original) => ({ ...(await original<object>()), sendManyChatText: vi.fn(async () => ({ raw: {} })) }))
vi.mock('@/lib/whatsapp/meta-api', async (original) => ({ ...(await original<object>()), sendTextMessage: vi.fn(async () => ({ messageId: 'wamid.1' })), sendMediaMessage: media }))
vi.mock('@/lib/whatsapp/encryption', () => ({ decrypt: () => 'token', encrypt: () => 'x', isLegacyFormat: () => false }))

function db(written: Array<Record<string, unknown>>, inserted: Array<Record<string, unknown>> = []) {
  const rows: Record<string, unknown> = {
    conversations: { id: 'cv', account_id: 'a', contact_id: 'ct', contact: { id: 'ct', phone: '+51900000000', blocked: false } },
    whatsapp_config: { id: 'w', phone_number_id: 'p', access_token: 't' },
    messages: { id: 'm' },
  }
  return {
    from: (table: string) => {
      const q: Record<string, unknown> = {}
      for (const m of ['select', 'eq']) q[m] = () => q
      q.insert = (values: Record<string, unknown>) => {
        if (table === 'messages') inserted.push(values)
        return q
      }
      q.update = (values: Record<string, unknown>) => {
        if (table === 'conversations') written.push(values)
        return q
      }
      q.single = q.maybeSingle = async () => ({ data: rows[table], error: null })
      q.then = (resolve: (v: unknown) => unknown) => resolve({ data: null, error: null })
      return q
    },
  } as never
}
const params = { conversationId: 'cv', messageType: 'text', contentText: 'Foto', origin: 'manual_reply' } as const

describe('preserveConversationState', () => {
  it('only moves the last message', async () => {
    const written: Array<Record<string, unknown>> = []
    await sendMessageToConversation(db(written), 'a', { ...params, preserveConversationState: true })
    expect(written).toHaveLength(1)
    expect(written[0]).toHaveProperty('last_message_text', 'Foto')
    expect(written[0]).not.toHaveProperty('unread_count')
    expect(written[0]).not.toHaveProperty('ai_handoff_summary')
    expect(pause).not.toHaveBeenCalled()
  })

  it('leaves an ordinary manual reply as it was', async () => {
    const written: Array<Record<string, unknown>> = []
    await sendMessageToConversation(db(written), 'a', params)
    expect(written[0]).toMatchObject({ unread_count: 0, ai_handoff_summary: null })
    expect(pause).toHaveBeenCalledTimes(1)
  })
})

describe('historyMediaUrl', () => {
  it('gives Meta the short-lived link with no caption and keeps the stable one in the history', async () => {
    const inserted: Array<Record<string, unknown>> = []
    await sendMessageToConversation(db([], inserted), 'a', { conversationId: 'cv', messageType: 'image', mediaUrl: 'https://signed/x', historyMediaUrl: '/api/orders/packaging-photos/p1' })
    expect(media).toHaveBeenCalledWith(expect.objectContaining({ kind: 'image', link: 'https://signed/x', caption: undefined }))
    expect(inserted[0]).toMatchObject({ content_type: 'image', content_text: null, media_url: '/api/orders/packaging-photos/p1' })
  })
})
