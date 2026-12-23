import { describe, it, expect, vi, beforeEach } from 'vitest'

// Shared, hoisted state the module mocks close over. Reset per test.
const h = vi.hoisted(() => ({
  runAutomationsForTrigger: vi.fn(),
  inboxPayload: null as unknown,

  dispatchInboundToFlows: vi.fn(),
  dispatchInboundToAiReply: vi.fn(),
  dispatchWebhookEvent: vi.fn(),
  state: {
    // Result the message upsert's .select() resolves to. A genuine insert
    // returns the row; a replayed delivery conflicts and returns [].
    messageUpsertResult: [{ id: 'msg-1' }] as { id: string }[],
    priorCustomerMsgCount: 0,
    /** Row `lookupInternalIdByMetaId` resolves for a `context.id`. */
    replyContextParent: null as { id: string } | null,
    conversation: { id: 'conv-1', unread_count: 0, account_id: 'acc-1' },
    upsertCalls: [] as { row: Record<string, unknown>; options: unknown }[],
    rpcCalls: [] as { name: string; args: Record<string, unknown> }[],
    campaignCalls: [] as Record<string, unknown>[],
    afterCallbacks: [] as (() => Promise<void> | void)[],
    automationStarted: 0,
    automationCompleted: 0,
    /** whatsapp_config.mirror_inbound_media for the matched row (#466). */
    mirrorInboundMedia: true as boolean | undefined,
    /** Objects the inbound-media mirror pushed into chat-media. */
    storageUploads: [] as {
      bucket: string
      path: string
      options: { contentType?: string }
    }[],
    /** Error the next storage upload resolves with, if any. */
    storageUploadError: null as { message: string } | null,
    /**
     * P1 Fase 2 — rows passed to `contacts.insert(...)`, in call order.
     * `findExistingContact` is fully mocked (see below), so a contact
     * INSERT only happens when a test explicitly makes that mock
     * return `null` for that call — everything else short-circuits
     * before ever reaching this table.
     */
    contactInsertCalls: [] as Record<string, unknown>[],
    /** Rows upserted into contact_ad_attributions (ad attribution), and the error the next one resolves with. */
    adUpserts: [] as { row: Record<string, unknown>; options: unknown }[],
    adUpsertError: null as { code: string } | null,
    /** Rows upserted into contact_ad_clicks (click history for Meta conversions), the error the next one resolves with, and whether it throws. */
    clickUpserts: [] as { row: Record<string, unknown>; options: unknown }[],
    clickUpsertError: null as { code: string } | null,
    clickUpsertThrows: false,
  },
}))

vi.mock('next/server', () => ({
  after: (cb: () => Promise<void> | void) => {
    h.state.afterCallbacks.push(cb)
  },
  NextResponse: {
    json: (body: unknown, init?: { status?: number }) => ({ body, init }),
  },
}))

vi.mock('@supabase/supabase-js', () => ({
  createClient: () => ({
    from(table: string) {
      switch (table) {
        case 'whatsapp_config':
          return {
            select: () => ({
              eq: () =>
                Promise.resolve({
                  data: [
                    {
                      account_id: 'acc-1',
                      user_id: 'user-1',
                      access_token: 'enc',
                      mirror_inbound_media: h.state.mirrorInboundMedia,
                    },
                  ],
                  error: null,
                }),
            }),
          }
        case 'conversations':
          // findOrCreateConversation: select().eq().eq().order().limit()
          return {
            select: () => ({
              eq: () => ({
                eq: () => ({
                  order: () => ({
                    limit: () =>
                      Promise.resolve({
                        data: [h.state.conversation],
                        error: null,
                      }),
                  }),
                }),
              }),
            }),
          }
        case 'contacts':
          // findOrCreateContact's create branch: insert(...).select().single()
          return {
            insert: (row: Record<string, unknown>) => {
              h.state.contactInsertCalls.push(row)
              return {
                select: () => ({
                  single: () =>
                    Promise.resolve({
                      data: { id: `contact-created-${h.state.contactInsertCalls.length}`, ...row },
                      error: null,
                    }),
                }),
              }
            },
          }
        case 'broadcast_recipients':
          // flagBroadcastReplyIfAny: select().eq().eq().in().order().limit()
          return {
            select: () => ({
              eq: () => ({
                eq: () => ({
                  in: () => ({
                    order: () => ({
                      limit: () =>
                        Promise.resolve({ data: [], error: null }),
                    }),
                  }),
                }),
              }),
            }),
          }
        case 'messages':
          return {
            // Two different chains land here, told apart by the count
            // option: the prior-message count (head request) and the
            // reply-context parent lookup.
            select: (_columns: string, options?: { head?: boolean }) =>
              options?.head
                ? // priorCustomerMsgCount: select('id',{count,head}).eq().eq()
                  {
                    eq: () => ({
                      eq: () => ({
                        or: () =>
                          Promise.resolve({
                            count: h.state.priorCustomerMsgCount,
                            error: null,
                          }),
                      }),
                    }),
                  }
                : // lookupInternalIdByMetaId: select('id').eq().eq().maybeSingle()
                  {
                    eq: () => ({
                      eq: () => ({
                        maybeSingle: () =>
                          Promise.resolve({
                            data: h.state.replyContextParent,
                            error: null,
                          }),
                      }),
                    }),
                  },
            // Idempotent insert: upsert(...).select('id')
            upsert: (row: Record<string, unknown>, options: unknown) => {
              h.state.upsertCalls.push({ row, options })
              return {
                select: () =>
                  Promise.resolve({
                    data: h.state.messageUpsertResult,
                    error: null,
                  }),
              }
            },
          }
        case 'contact_ad_attributions':
          return {
            upsert: (row: Record<string, unknown>, options: unknown) => {
              h.state.adUpserts.push({ row, options })
              return Promise.resolve({ error: h.state.adUpsertError })
            },
          }
        case 'contact_ad_clicks':
          return {
            upsert: (row: Record<string, unknown>, options: unknown) => {
              if (h.state.clickUpsertThrows) throw new Error('click history unavailable')
              h.state.clickUpserts.push({ row, options })
              return Promise.resolve({ error: h.state.clickUpsertError })
            },
          }
        default:
          throw new Error(`unexpected table: ${table}`)
      }
    },
    rpc: (name: string, args: Record<string, unknown>) => {
      // The dispatch ledger (F3) answers "unavailable" here (data: null), which must reproduce the previous behaviour exactly; its own
      // calls are not part of what these tests assert about the business RPCs.
      // Campaign seller assignment is recorded apart: the counts below are about message processing.
      if (name === 'assign_conversation_from_campaign') h.state.campaignCalls.push(args)
      else if (!name.startsWith('inbound_dispatch_')) h.state.rpcCalls.push({ name, args })
      return Promise.resolve({ data: null, error: null })
    },
    // Service-role Storage, used by the inbound-media mirror (#466).
    storage: {
      from(bucket: string) {
        return {
          upload: (
            path: string,
            _body: unknown,
            options: { contentType?: string },
          ) => {
            h.state.storageUploads.push({ bucket, path, options })
            return Promise.resolve({ error: h.state.storageUploadError })
          },
          getPublicUrl: (path: string) => ({
            data: { publicUrl: `https://cdn.test/${bucket}/${path}` },
          }),
        }
      },
    },
  }),
}))

vi.mock('@/lib/whatsapp/encryption', () => ({
  decrypt: () => 'plain-token',
  encrypt: (v: string) => v,
  isLegacyFormat: () => false,
}))
vi.mock('@/lib/whatsapp/meta-api', () => ({
  getMediaUrl: vi.fn(),
  downloadMedia: vi.fn(),
}))
vi.mock('@/lib/contacts/dedupe', () => ({
  findExistingContact: vi.fn(async () => ({
    id: 'contact-1',
    name: 'Ada',
    phone: '15551230000',
  })),
  isUniqueViolation: () => false,
}))
vi.mock('@/lib/whatsapp/webhook-signature', () => ({
  verifyMetaWebhookSignature: () => true,
}))
// Multi-tenant secret resolution (feat/per-account-meta-app-secret) is
// covered on its own in webhook-tenant-secret.test.ts. Stubbing it here
// with a non-empty candidate list keeps this file focused on inbound
// PROCESSING behavior — it only needs the route to get PAST the
// signature-verification gate, which also requires verifyMetaWebhookSignature
// above to report `true`.
vi.mock('@/lib/whatsapp/webhook-tenant-secret', () => ({
  resolveWebhookSignatureSecrets: async () => ['stub-secret'],
}))
vi.mock('@/lib/whatsapp/template-webhook', () => ({
  isTemplateWebhookField: () => false,
  handleTemplateWebhookChange: vi.fn(),
}))
vi.mock('@/lib/automations/engine', () => ({
  runAutomationsForTrigger: h.runAutomationsForTrigger,
}))
vi.mock('@/lib/flows/engine', () => ({
  dispatchInboundToFlows: h.dispatchInboundToFlows,
}))
vi.mock('@/lib/ai/auto-reply', () => ({
  dispatchInboundToAiReply: h.dispatchInboundToAiReply,
}))
vi.mock('@/lib/webhooks/deliver', () => ({
  dispatchWebhookEvent: h.dispatchWebhookEvent,
}))

vi.mock('@/lib/whatsapp/webhook-inbox', () => ({
  // Existing route tests focus on downstream processing. The queue/RPC
  // contract, lease fencing and failure handling have their own tests.
  enqueueVerifiedWebhook: async (_db: unknown, _raw: string, payload: unknown) => {
    h.inboxPayload = payload
    return 'qa-event'
  },
  drainWebhookInbox: async (_db: unknown, handler: (payload: unknown) => Promise<void>) => {
    // Real worker records errors for retry rather than propagating them
    // beyond Next after(); the route still returned 200 after enqueue.
    try {
      await handler(h.inboxPayload)
      return { claimed: 1, processed: 1, failed: 0 }
    } catch {
      return { claimed: 1, processed: 0, failed: 1 }
    }
  },
}))

import { POST } from './route'
import { getMediaUrl, downloadMedia } from '@/lib/whatsapp/meta-api'
import { findExistingContact } from '@/lib/contacts/dedupe'

const mockGetMediaUrl = vi.mocked(getMediaUrl)
const mockDownloadMedia = vi.mocked(downloadMedia)

const TEXT_MESSAGE = {
  id: 'wamid.TEST1',
  from: '15551230000',
  timestamp: '1700000000',
  type: 'text',
  text: { body: 'hello' },
}

const DEFAULT_CONTACT = { wa_id: '15551230000', profile: { name: 'Ada' } }

function inboundRequest(
  message: Record<string, unknown> = TEXT_MESSAGE,
  contact: Record<string, unknown> = DEFAULT_CONTACT,
) {
  const body = {
    entry: [
      {
        changes: [
          {
            field: 'messages',
            value: {
              metadata: { phone_number_id: 'pn-1' },
              contacts: [contact],
              messages: [message],
            },
          },
        ],
      },
    ],
  }
  return {
    text: async () => JSON.stringify(body),
    headers: { get: () => 'sha256=stub' },
  } as unknown as Request
}

async function runWebhook(
  message?: Record<string, unknown>,
  contact?: Record<string, unknown>,
) {
  const res = await POST(inboundRequest(message, contact))
  // Drain the after() callback(s) queued by THIS call exactly as the
  // runtime would, then empty the queue — a test that calls runWebhook
  // more than once (e.g. two separate webhook deliveries) must not
  // re-run an earlier call's already-drained callback a second time.
  const callbacks = h.state.afterCallbacks.splice(0, h.state.afterCallbacks.length)
  for (const cb of callbacks) await cb()
  return res
}

beforeEach(() => {
  vi.clearAllMocks()
  h.state.messageUpsertResult = [{ id: 'msg-1' }]
  h.state.priorCustomerMsgCount = 0
  h.state.replyContextParent = null
  h.state.conversation = { id: 'conv-1', unread_count: 0, account_id: 'acc-1' }
  h.state.upsertCalls = []
  h.state.rpcCalls = []
  h.state.campaignCalls = []
  h.state.afterCallbacks = []
  h.state.automationStarted = 0
  h.state.automationCompleted = 0
  h.state.mirrorInboundMedia = true
  h.state.storageUploads = []
  h.state.storageUploadError = null
  h.state.contactInsertCalls = []
  h.state.adUpserts = []
  h.state.adUpsertError = null
  h.state.clickUpserts = []
  h.state.clickUpsertError = null
  h.state.clickUpsertThrows = false
  mockGetMediaUrl.mockResolvedValue({
    url: 'https://lookaside.fbsbx.com/whatsapp/abc',
    mimeType: 'image/jpeg',
    fileSize: 2048,
  })
  mockDownloadMedia.mockResolvedValue({
    buffer: Buffer.alloc(2048),
    contentType: 'image/jpeg',
  })
  h.dispatchInboundToFlows.mockResolvedValue({ consumed: false })
  h.dispatchInboundToAiReply.mockResolvedValue(undefined)
  h.dispatchWebhookEvent.mockResolvedValue(undefined)
  h.runAutomationsForTrigger.mockImplementation(() => {
    h.state.automationStarted++
    return new Promise<void>((resolve) => {
      setTimeout(() => {
        h.state.automationCompleted++
        resolve()
      }, 0)
    })
  })
})

describe('inbound webhook: idempotent insert (#367)', () => {
  it('a genuine first delivery persists once and fans out downstream', async () => {
    await runWebhook()

    // Inserted via upsert with the (conversation_id, message_id) conflict
    // target — not a bare insert.
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.upsertCalls[0].options).toMatchObject({
      onConflict: 'conversation_id,message_id',
      ignoreDuplicates: true,
    })
    // Downstream side effects ran exactly once.
    expect(h.state.rpcCalls).toHaveLength(1)
    expect(h.dispatchInboundToFlows).toHaveBeenCalledTimes(1)
    expect(h.dispatchWebhookEvent).toHaveBeenCalledTimes(1)
  })

  it('a replayed delivery is a no-op: no unread bump, no fan-out', async () => {
    // Upsert hits the unique index and returns no row.
    h.state.messageUpsertResult = []

    await runWebhook()

    expect(h.state.upsertCalls).toHaveLength(1)
    // None of the downstream side effects fire on a replay.
    expect(h.state.rpcCalls).toHaveLength(0)
    expect(h.dispatchInboundToFlows).not.toHaveBeenCalled()
    expect(h.runAutomationsForTrigger).not.toHaveBeenCalled()
    expect(h.dispatchInboundToAiReply).not.toHaveBeenCalled()
    expect(h.dispatchWebhookEvent).not.toHaveBeenCalled()
  })
})

describe('inbound webhook: atomic unread bump (#369)', () => {
  it('increments unread through the DB-side RPC, not a read-modify-write', async () => {
    await runWebhook()

    expect(h.state.rpcCalls).toHaveLength(1)
    expect(h.state.rpcCalls[0]).toMatchObject({
      name: 'bump_conversation_on_inbound',
      args: { p_conversation_id: 'conv-1' },
    })
  })
})

describe('inbound webhook: template quick-reply buttons (#478)', () => {
  // A customer tapping a QUICK_REPLY button on a broadcast template.
  // `context.id` points at the template message we sent — which the
  // broadcast path never wrote to `messages`, so the parent lookup
  // legitimately misses and the reply is stored unquoted.
  const templateButtonTap = {
    id: 'wamid.BTN1',
    from: '15551230000',
    timestamp: '1700000000',
    type: 'button',
    button: { text: 'Yes, interested', payload: 'YES_INTERESTED' },
    context: { id: 'wamid.BROADCAST1' },
  }

  it('stores the tap as an interactive reply, not an unsupported message', async () => {
    await runWebhook(templateButtonTap)

    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.upsertCalls[0].row).toMatchObject({
      content_type: 'interactive',
      content_text: 'Yes, interested',
      interactive_reply_id: 'YES_INTERESTED',
      reply_to_message_id: null,
    })
  })

  it('routes the tap to flows and fires the interactive_reply trigger', async () => {
    await runWebhook(templateButtonTap)

    expect(h.dispatchInboundToFlows).toHaveBeenCalledWith(
      expect.objectContaining({
        message: {
          kind: 'interactive_reply',
          reply_id: 'YES_INTERESTED',
          reply_title: 'Yes, interested',
          meta_message_id: 'wamid.BTN1',
          // FLOW-01: the tapped message travels with the tap so a late one can find the run that asked.
          context_message_id: 'wamid.BROADCAST1',
        },
      }),
    )
    const triggers = h.runAutomationsForTrigger.mock.calls.map(
      (call) => (call[0] as { triggerType: string }).triggerType,
    )
    expect(triggers).toContain('interactive_reply')
    // The AI auto-reply must stay out of it — a button tap is not a
    // free-text question.
    expect(h.dispatchInboundToAiReply).not.toHaveBeenCalled()
  })

  it('falls back to the label when the template button carries no payload', async () => {
    await runWebhook({
      ...templateButtonTap,
      button: { text: 'Track my order' },
    })

    expect(h.state.upsertCalls[0].row).toMatchObject({
      content_type: 'interactive',
      content_text: 'Track my order',
      interactive_reply_id: 'Track my order',
    })
  })
})

describe('inbound webhook: inbound media is mirrored (#466)', () => {
  const IMAGE_MESSAGE = {
    id: 'wamid.IMG1',
    from: '15551230000',
    timestamp: '1700000000',
    type: 'image',
    image: { id: '1234567890123456', mime_type: 'image/jpeg', caption: 'hi' },
  }

  it('stores a durable bucket URL instead of the expiring proxy path', async () => {
    await runWebhook(IMAGE_MESSAGE)

    expect(h.state.storageUploads).toHaveLength(1)
    expect(h.state.storageUploads[0].bucket).toBe('chat-media')
    expect(h.state.storageUploads[0].path).toBe(
      'account-acc-1/inbound/1234567890123456-image-1700000000.jpg',
    )
    expect(h.state.upsertCalls[0].row).toMatchObject({
      media_url:
        'https://cdn.test/chat-media/account-acc-1/inbound/1234567890123456-image-1700000000.jpg',
      // Meta's MIME type used to be discarded outright (`void mediaType`).
      media_type: 'image/jpeg',
    })
  })

  it('falls back to the proxy URL when the upload is refused', async () => {
    h.state.storageUploadError = { message: 'mime type not supported' }

    await runWebhook(IMAGE_MESSAGE)

    // The message still lands, and it still lands with a usable URL —
    // the mirror failing must never cost us the message.
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.upsertCalls[0].row).toMatchObject({
      media_url: '/api/whatsapp/media/1234567890123456',
      media_type: 'image/jpeg',
    })
  })

  it('falls back to the proxy URL when the download from Meta throws', async () => {
    mockDownloadMedia.mockRejectedValueOnce(new Error('Media download failed: 404'))

    await runWebhook(IMAGE_MESSAGE)

    expect(h.state.upsertCalls[0].row).toMatchObject({
      media_url: '/api/whatsapp/media/1234567890123456',
    })
  })

  it('skips media larger than the bucket accepts, without downloading it', async () => {
    mockGetMediaUrl.mockResolvedValue({
      url: 'https://lookaside.fbsbx.com/whatsapp/big',
      mimeType: 'application/pdf',
      fileSize: 40 * 1024 * 1024,
    })

    await runWebhook({
      id: 'wamid.DOC1',
      from: '15551230000',
      timestamp: '1700000000',
      type: 'document',
      document: {
        id: '999',
        mime_type: 'application/pdf',
        filename: 'huge.pdf',
      },
    })

    expect(mockDownloadMedia).not.toHaveBeenCalled()
    expect(h.state.storageUploads).toHaveLength(0)
    expect(h.state.upsertCalls[0].row).toMatchObject({
      media_url: '/api/whatsapp/media/999',
      media_type: 'application/pdf',
    })
  })

  it("names the object after a document's own filename", async () => {
    mockGetMediaUrl.mockResolvedValue({
      url: 'https://lookaside.fbsbx.com/whatsapp/doc',
      mimeType: 'application/pdf',
      fileSize: 4096,
    })
    mockDownloadMedia.mockResolvedValue({
      buffer: Buffer.alloc(4096),
      contentType: 'application/pdf',
    })

    await runWebhook({
      id: 'wamid.DOC2',
      from: '15551230000',
      timestamp: '1700000000',
      type: 'document',
      document: {
        id: '1234567890123456',
        mime_type: 'application/pdf',
        filename: 'invoice.pdf',
        caption: 'have a look',
      },
    })

    expect(h.state.storageUploads[0].path).toBe(
      'account-acc-1/inbound/1234567890123456-invoice.pdf',
    )
  })

  it('does not mirror when the account has opted out', async () => {
    h.state.mirrorInboundMedia = false

    await runWebhook(IMAGE_MESSAGE)

    expect(mockDownloadMedia).not.toHaveBeenCalled()
    expect(h.state.storageUploads).toHaveLength(0)
    expect(h.state.upsertCalls[0].row).toMatchObject({
      media_url: '/api/whatsapp/media/1234567890123456',
      // Still recorded — the MIME type costs nothing and makes the
      // download name right even for proxied media.
      media_type: 'image/jpeg',
    })
  })

  it('mirrors when the column is absent, e.g. a row read before migration 039', async () => {
    h.state.mirrorInboundMedia = undefined

    await runWebhook(IMAGE_MESSAGE)

    expect(h.state.storageUploads).toHaveLength(1)
  })

  it('leaves text messages alone', async () => {
    await runWebhook()

    expect(mockGetMediaUrl).not.toHaveBeenCalled()
    expect(h.state.storageUploads).toHaveLength(0)
    expect(h.state.upsertCalls[0].row).toMatchObject({ media_type: null })
  })
})

describe('inbound webhook: after() awaits automations (#368)', () => {
  it('every triggered automation settles before the after() callback resolves', async () => {
    await runWebhook()

    // first_inbound_message + new_message_received + keyword_match.
    expect(h.state.automationStarted).toBe(3)
    // If the dispatches were fire-and-forget, completed would still be 0
    // here — the callback would have resolved before the timers fired.
    expect(h.state.automationCompleted).toBe(3)
  })
})

// ============================================================
// P0 — BLOQUEO INTERNO DE CONTACTOS. A blocked contact's inbound
// message must hard-stop right after contact resolution: no
// conversation, no message insert, no unread bump, no media
// mirror/download, no Flow/Automation/AI dispatch, no outbound
// webhook event. Only a content-free counter is recorded.
// ============================================================
describe('inbound webhook: blocked contact (P0 contact blocking)', () => {
  it('records the blocked-inbound counter and does nothing else', async () => {
    vi.mocked(findExistingContact).mockResolvedValueOnce({
      id: 'contact-1',
      name: 'Ada',
      phone: '15551230000',
      blocked: true,
    } as never)

    await runWebhook()

    const blockedCall = h.state.rpcCalls.find((c) => c.name === 'record_blocked_inbound')
    expect(blockedCall).toBeDefined()
    expect(blockedCall!.args).toMatchObject({
      p_contact_id: 'contact-1',
      p_account_id: 'acc-1',
    })

    expect(h.state.upsertCalls).toHaveLength(0)
    expect(mockGetMediaUrl).not.toHaveBeenCalled()
    expect(mockDownloadMedia).not.toHaveBeenCalled()
    expect(h.state.storageUploads).toHaveLength(0)
    expect(h.dispatchInboundToFlows).not.toHaveBeenCalled()
    expect(h.runAutomationsForTrigger).not.toHaveBeenCalled()
    expect(h.dispatchInboundToAiReply).not.toHaveBeenCalled()
    expect(h.dispatchWebhookEvent).not.toHaveBeenCalled()
  })

  it('a non-blocked contact on the same webhook keeps working exactly as before', async () => {
    // Default mock (no override) — blocked is undefined/falsy.
    await runWebhook()

    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.rpcCalls.some((c) => c.name === 'record_blocked_inbound')).toBe(false)
  })
})

// ============================================================
// P1 Fase 2 — SENDER IDENTITY RESOLUTION
// (docs/P1_DUPLICATE_CHATS_AUDIT.md section Q — the "Juor Nuevo"
// incident). `message.from` arriving empty/unresolved used to fall
// straight through to `findOrCreateContact` and silently insert a
// contact with `phone: ''` — a fresh contact + conversation on every
// such message. These tests exercise the fix end-to-end through the
// real webhook route, not just the resolver unit (see
// resolve-sender-identity.test.ts for the pure case-by-case coverage).
// ============================================================
describe('inbound webhook: sender identity resolution (P1 Fase 2)', () => {
  it('message.from empty, contact.wa_id valid — falls back to wa_id and creates exactly one contact', async () => {
    vi.mocked(findExistingContact).mockResolvedValueOnce(null)

    await runWebhook(
      { ...TEXT_MESSAGE, id: 'wamid.FALLBACK1', from: '' },
      { wa_id: '15559990000', profile: { name: 'Fallback Person' } },
    )

    expect(h.state.contactInsertCalls).toHaveLength(1)
    expect(h.state.contactInsertCalls[0]).toMatchObject({
      phone: '15559990000',
      name: 'Fallback Person',
    })
    expect(h.state.upsertCalls).toHaveLength(1)
  })

  it('REGRESSION (Juor Nuevo): two separate deliveries with message.from empty but the same contact.wa_id resolve to ONE contact and ONE conversation', async () => {
    const contact = { wa_id: '15558880000', profile: { name: 'Juor Nuevo' } }

    // Delivery 1: no existing contact yet — this is the one that creates it.
    vi.mocked(findExistingContact).mockResolvedValueOnce(null)
    await runWebhook({ ...TEXT_MESSAGE, id: 'wamid.JUOR1', from: '' }, contact)

    expect(h.state.contactInsertCalls).toHaveLength(1)
    const createdContactId = 'contact-created-1'

    // Delivery 2: same real contact — now found by identity (its wa_id
    // resolved to the same phone as delivery 1), so no second INSERT.
    vi.mocked(findExistingContact).mockResolvedValueOnce({
      id: createdContactId,
      name: 'Juor Nuevo',
      phone: '15558880000',
    } as never)
    await runWebhook({ ...TEXT_MESSAGE, id: 'wamid.JUOR2', from: '' }, contact)

    // The bug this regresses: THREE messages like these used to produce
    // THREE contacts and THREE conversations. Here, still exactly one
    // contact was ever created, and both messages landed in the same
    // conversation.
    expect(h.state.contactInsertCalls).toHaveLength(1)
    expect(h.state.upsertCalls).toHaveLength(2)
    expect(h.state.upsertCalls[0].row).toMatchObject({
      conversation_id: 'conv-1',
      message_id: 'wamid.JUOR1',
    })
    expect(h.state.upsertCalls[1].row).toMatchObject({
      conversation_id: 'conv-1',
      message_id: 'wamid.JUOR2',
    })
  })

  it('message.from empty, contact.wa_id also empty — creates nothing and never even queries contacts', async () => {
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {})

    await runWebhook(
      { ...TEXT_MESSAGE, id: 'wamid.MISSING1', from: '' },
      { wa_id: '', profile: { name: 'Nobody' } },
    )

    expect(findExistingContact).not.toHaveBeenCalled()
    expect(h.state.contactInsertCalls).toHaveLength(0)
    expect(h.state.upsertCalls).toHaveLength(0)
    expect(h.state.rpcCalls).toHaveLength(0)
    expect(h.dispatchInboundToFlows).not.toHaveBeenCalled()
    expect(h.runAutomationsForTrigger).not.toHaveBeenCalled()
    expect(h.dispatchInboundToAiReply).not.toHaveBeenCalled()
    expect(h.dispatchWebhookEvent).not.toHaveBeenCalled()
    expect(warnSpy).toHaveBeenCalledWith(
      '[webhook] inbound message dropped — sender identity unresolved',
      expect.objectContaining({ reason: 'missing_sender_identity' }),
    )

    warnSpy.mockRestore()
  })

  it('message.from and contact.wa_id both valid but genuinely different numbers — NEVER drops a message with a valid from; processes using message.from and warns', async () => {
    // P1 Fase 2 adversarial review: an earlier version of the resolver
    // refused to persist anything here. That was itself a regression —
    // contacts[]/messages[] pairing by index isn't formally guaranteed
    // by Meta's payload shape, so a disagreeing wa_id is at least as
    // likely to be an unrelated/misaligned field as a "wrong" from. A
    // valid message.from must never be silently dropped over it.
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {})
    vi.mocked(findExistingContact).mockResolvedValueOnce(null)

    await runWebhook(
      { ...TEXT_MESSAGE, id: 'wamid.MISMATCH1', from: '15551230000' },
      { wa_id: '442071838750', profile: { name: 'Someone Else' } },
    )

    expect(h.state.contactInsertCalls).toHaveLength(1)
    expect(h.state.contactInsertCalls[0]).toMatchObject({ phone: '15551230000' })
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(warnSpy).toHaveBeenCalledWith(
      '[webhook] sender identity mismatch (using message.from; not dropped)',
      expect.objectContaining({
        reason: 'sender_identity_mismatch',
        message_id: 'wamid.MISMATCH1',
      }),
    )

    warnSpy.mockRestore()
  })

  it('message.from and contact.wa_id present, different digits, but a phonesMatch() trunk-prefix variant — still processes using message.from, with a warning', async () => {
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {})
    vi.mocked(findExistingContact).mockResolvedValueOnce(null)

    // Same last-8-digits pair used in phone-utils' own phonesMatch example.
    // Behaves identically to the "genuinely different" case above now —
    // the fuzzy-vs-different distinction no longer changes the outcome,
    // only that both are logged the same way.
    await runWebhook(
      { ...TEXT_MESSAGE, id: 'wamid.FUZZY1', from: '37063949836' },
      { wa_id: '370063949836', profile: { name: 'Trunk Variant' } },
    )

    expect(h.state.contactInsertCalls).toHaveLength(1)
    expect(h.state.contactInsertCalls[0]).toMatchObject({ phone: '37063949836' })
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(warnSpy).toHaveBeenCalledWith(
      '[webhook] sender identity mismatch (using message.from; not dropped)',
      expect.objectContaining({
        reason: 'sender_identity_mismatch',
        message_id: 'wamid.FUZZY1',
      }),
    )

    warnSpy.mockRestore()
  })
})

describe('inbound webhook: ad attribution ("Origen del cliente")', () => {
  const AD = {
    source_type: 'ad',
    source_id: '120000000000001',
    source_url: 'https://www.instagram.com/p/abc/',
    headline: 'Taladro inalámbrico 20V',
    ctwa_clid: 'clid-1',
  }

  it('a first message with an ad referral stores it for that contact and account (first wins), without touching the normal processing', async () => {
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })

    expect(h.state.adUpserts).toHaveLength(1)
    expect(h.state.adUpserts[0].row).toMatchObject({
      contact_id: 'contact-1',
      account_id: 'acc-1',
      source_type: 'ad',
      source_id: '120000000000001',
      headline: 'Taladro inalámbrico 20V',
      ctwa_clid: 'clid-1',
    })
    expect(h.state.adUpserts[0].options).toEqual({ onConflict: 'contact_id', ignoreDuplicates: true })
    // Existing behaviour is identical to a message without a referral.
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.rpcCalls).toHaveLength(1)
    expect(h.dispatchInboundToFlows).toHaveBeenCalledTimes(1)
    expect(h.dispatchWebhookEvent).toHaveBeenCalledTimes(1)
  })

  it('a message without a referral never writes attribution (so a later plain message cannot clear the origin)', async () => {
    await runWebhook()
    expect(h.state.adUpserts).toHaveLength(0)
    expect(h.dispatchInboundToFlows).toHaveBeenCalledTimes(1)
  })

  it('a later message with ANOTHER ad is sent as insert-if-absent, so the first attribution is kept (V1)', async () => {
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })
    await runWebhook({ ...TEXT_MESSAGE, id: 'wamid.TEST2', referral: { ...AD, source_id: '999', headline: 'Otro anuncio' } })
    expect(h.state.adUpserts).toHaveLength(2)
    for (const call of h.state.adUpserts) expect(call.options).toEqual({ onConflict: 'contact_id', ignoreDuplicates: true })
  })

  it('a replayed delivery does not touch attribution', async () => {
    h.state.messageUpsertResult = []
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })
    expect(h.state.adUpserts).toHaveLength(0)
  })

  it('an organic post referral is not advertising and is not stored', async () => {
    await runWebhook({ ...TEXT_MESSAGE, referral: { ...AD, source_type: 'post' } })
    expect(h.state.adUpserts).toHaveLength(0)
  })

  it('a failing attribution write never breaks the message', async () => {
    h.state.adUpsertError = { code: '42501' }
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.dispatchInboundToFlows).toHaveBeenCalledTimes(1)
  })
})

describe('inbound webhook: ad click history (Meta conversions) does not affect message processing', () => {
  const AD = { source_type: 'ad', source_id: '120000000000001', headline: 'Taladro', ctwa_clid: 'clid-1' }

  it('asks for the campaign seller with that account, conversation and ad, and only for an ad click', async () => {
    await runWebhook()
    await runWebhook({ ...TEXT_MESSAGE, id: 'wamid.POST', referral: { ...AD, source_type: 'post' } })
    expect(h.state.campaignCalls).toHaveLength(0)
    await runWebhook({ ...TEXT_MESSAGE, id: 'wamid.AD', referral: AD })
    expect(h.state.campaignCalls).toEqual([{ p_account: 'acc-1', p_conversation: expect.any(String), p_ad_id: '120000000000001' }])
  })

  it('records the click for that account/contact, idempotent per ctwa_clid, next to the unchanged first attribution', async () => {
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })
    expect(h.state.clickUpserts).toHaveLength(1)
    expect(h.state.clickUpserts[0].row).toMatchObject({ account_id: 'acc-1', contact_id: 'contact-1', ctwa_clid: 'clid-1', source_id: '120000000000001' })
    expect(h.state.clickUpserts[0].options).toEqual({ onConflict: 'account_id,contact_id,ctwa_clid', ignoreDuplicates: true })
    expect(h.state.adUpserts).toHaveLength(1)
    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.rpcCalls).toHaveLength(1)
    expect(h.dispatchInboundToFlows).toHaveBeenCalledTimes(1)
    expect(h.dispatchWebhookEvent).toHaveBeenCalledTimes(1)
  })

  it('no referral, organic post, replayed delivery or referral without ctwa_clid: nothing is recorded', async () => {
    await runWebhook()
    await runWebhook({ ...TEXT_MESSAGE, referral: { ...AD, source_type: 'post' } })
    await runWebhook({ ...TEXT_MESSAGE, referral: { source_type: 'ad', source_id: '1' } })
    h.state.messageUpsertResult = []
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })
    expect(h.state.clickUpserts).toHaveLength(0)
  })

  it('a failing or throwing click write never breaks the message, the conversation update or the Flows dispatch', async () => {
    for (const mode of ['error', 'throw'] as const) {
      h.dispatchInboundToFlows.mockClear()
      h.state.upsertCalls.length = 0
      h.state.rpcCalls.length = 0
      h.state.clickUpsertError = mode === 'error' ? { code: '42501' } : null
      h.state.clickUpsertThrows = mode === 'throw'
      await runWebhook({ ...TEXT_MESSAGE, id: `wamid.${mode}`, referral: AD })
      expect(h.state.upsertCalls).toHaveLength(1)
      expect(h.state.rpcCalls).toHaveLength(1)
      expect(h.dispatchInboundToFlows).toHaveBeenCalledTimes(1)
    }
  })

  it('the click is recorded AFTER the message insert: a failed insert records nothing', async () => {
    h.state.messageUpsertResult = []
    await runWebhook({ ...TEXT_MESSAGE, referral: AD })
    expect(h.state.clickUpserts).toHaveLength(0)
    expect(h.dispatchInboundToFlows).not.toHaveBeenCalled()
  })
})


describe('call permission replies', () => {
  const reply = (response: string, source: string) => ({
    id: 'wamid.PERMISSION',
    from: '15551230000',
    timestamp: '1700000000',
    type: 'interactive',
    context: { id: 'wacid.CALL' },
    interactive: {
      type: 'call_permission_reply',
      call_permission_reply: { response, response_source: source, is_permanent: false, expiration_timestamp: 1700604800 },
    },
  })

  it.each([
    ['accept', 'automatic', 'call_permission:automatic', 'Permiso de llamada concedido automáticamente'],
    ['accept', 'user_action', 'call_permission:accepted', 'El cliente autorizó las llamadas'],
    ['reject', 'user_action', 'call_permission:rejected', 'El cliente rechazó las llamadas'],
  ])('stores %s (%s) as a notice and dispatches nothing', async (response, source, marker, text) => {
    await runWebhook(reply(response, source))

    expect(h.state.upsertCalls).toHaveLength(1)
    expect(h.state.upsertCalls[0].row).toMatchObject({
      sender_type: 'customer',
      content_type: 'interactive',
      content_text: text,
      interactive_reply_id: marker,
      message_id: 'wamid.PERMISSION',
    })
    expect(h.state.rpcCalls.map((c) => c.name)).not.toContain('bump_conversation_on_inbound')
    expect(h.dispatchInboundToFlows).not.toHaveBeenCalled()
    expect(h.runAutomationsForTrigger).not.toHaveBeenCalled()
    expect(h.dispatchInboundToAiReply).not.toHaveBeenCalled()
    expect(h.dispatchWebhookEvent).not.toHaveBeenCalled()
  })
})
