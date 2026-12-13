import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest';
import type { SupabaseClient } from '@supabase/supabase-js';

import {
  sendMessageToConversation,
  SendMessageError,
  resolveOutboundTransport,
  type SendMessageParams,
} from './send-message';
import { ManyChatApiError } from '@/lib/manychat/api';

// A db that explodes if touched — these tests cover the param
// validation that MUST short-circuit before any query runs.
function noDb(): SupabaseClient {
  return {
    from() {
      throw new Error('db should not be queried for invalid params');
    },
  } as unknown as SupabaseClient;
}

async function expectSendError(
  params: SendMessageParams,
  status: number,
  messageMatch?: RegExp
) {
  await expect(
    sendMessageToConversation(noDb(), 'acct-1', params)
  ).rejects.toBeInstanceOf(SendMessageError);
  await sendMessageToConversation(noDb(), 'acct-1', params).catch(
    (e: SendMessageError) => {
      expect(e.status).toBe(status);
      if (messageMatch) expect(e.message).toMatch(messageMatch);
    }
  );
}

describe('sendMessageToConversation — param validation (pre-DB)', () => {
  const base = { conversationId: 'cv-1' };

  it('requires conversation_id and message_type', async () => {
    await expectSendError({ conversationId: '', messageType: 'text' }, 400);
    await expectSendError({ conversationId: 'cv-1', messageType: '' }, 400);
  });

  it('rejects an unsupported message_type', async () => {
    await expectSendError(
      { ...base, messageType: 'carrier-pigeon' },
      400,
      /Unsupported message_type/
    );
  });

  it('requires content_text for text messages', async () => {
    await expectSendError(
      { ...base, messageType: 'text' },
      400,
      /content_text is required/
    );
  });

  it('requires template_name for template messages', async () => {
    await expectSendError(
      { ...base, messageType: 'template' },
      400,
      /template_name is required/
    );
  });

  it('requires media_url for media kinds', async () => {
    for (const kind of ['image', 'video', 'document', 'audio']) {
      await expectSendError(
        { ...base, messageType: kind },
        400,
        /media_url is required/
      );
    }
  });

  it('rejects an over-long media caption (non-audio)', async () => {
    await expectSendError(
      {
        ...base,
        messageType: 'image',
        mediaUrl: 'https://x/y.jpg',
        contentText: 'a'.repeat(1025),
      },
      400,
      /1024-character limit/
    );
  });

  it('requires a valid interactive payload for interactive messages', async () => {
    // Missing payload entirely.
    await expectSendError(
      { ...base, messageType: 'interactive' },
      400,
      /payload is required/
    );
    // Too many buttons.
    await expectSendError(
      {
        ...base,
        messageType: 'interactive',
        interactivePayload: {
          kind: 'buttons',
          body: 'Pick one',
          buttons: [
            { id: 'a', title: 'A' },
            { id: 'b', title: 'B' },
            { id: 'c', title: 'C' },
            { id: 'd', title: 'D' },
          ],
        },
      },
      400,
      /at most 3 buttons/
    );
    // Over-long button title.
    await expectSendError(
      {
        ...base,
        messageType: 'interactive',
        interactivePayload: {
          kind: 'buttons',
          body: 'Pick one',
          buttons: [{ id: 'a', title: 'x'.repeat(21) }],
        },
      },
      400,
      /20-character limit/
    );
  });

  it('allows a long "caption" on audio (audio carries none) — so it reaches the DB', async () => {
    // Audio is exempt from the caption cap, so validation passes and we
    // proceed to the conversation lookup — proven by the stub throwing.
    const spy = vi.fn(() => {
      throw new Error('reached DB');
    });
    const db = { from: spy } as unknown as SupabaseClient;
    await expect(
      sendMessageToConversation(db, 'acct-1', {
        ...base,
        messageType: 'audio',
        mediaUrl: 'https://x/y.ogg',
        contentText: 'a'.repeat(2000),
      })
    ).rejects.toThrow('reached DB');
    expect(spy).toHaveBeenCalledWith('conversations');
  });

  // -------------------------------------------------------------------
  // P0.1 — voice_note is only meaningful on an audio send. Combining it
  // with any other message_type must 400 rather than silently ignoring
  // the flag (a caller who thinks they sent a voice note deserves to
  // know their request was rejected, not to have it quietly downgraded).
  // -------------------------------------------------------------------
  it('rejects voice_note=true combined with a non-audio message_type', async () => {
    await expectSendError(
      { ...base, messageType: 'image', mediaUrl: 'https://x/y.jpg', voiceNote: true },
      400,
      /voice_note is only valid for message_type "audio"/
    );
    await expectSendError(
      { ...base, messageType: 'video', mediaUrl: 'https://x/y.mp4', voiceNote: true },
      400,
      /voice_note is only valid/
    );
    await expectSendError(
      { ...base, messageType: 'document', mediaUrl: 'https://x/y.pdf', voiceNote: true },
      400,
      /voice_note is only valid/
    );
    await expectSendError(
      { ...base, messageType: 'text', contentText: 'hi', voiceNote: true },
      400,
      /voice_note is only valid/
    );
  });

  it('allows voice_note=true on an audio send to pass validation', async () => {
    const spy = vi.fn(() => {
      throw new Error('reached DB');
    });
    const db = { from: spy } as unknown as SupabaseClient;
    await expect(
      sendMessageToConversation(db, 'acct-1', {
        ...base,
        messageType: 'audio',
        mediaUrl: 'https://x/y.ogg',
        voiceNote: true,
      })
    ).rejects.toThrow('reached DB');
  });
});

describe('SendMessageError', () => {
  it('carries a machine code and an HTTP status', () => {
    const e = new SendMessageError('meta_error', 'boom', 502);
    expect(e.code).toBe('meta_error');
    expect(e.status).toBe(502);
    expect(e).toBeInstanceOf(Error);
  });
});

// ============================================================
// Full send path — what actually lands in `messages` (issue #483).
// ============================================================

const sendTemplateMessage = vi.fn(async () => ({ messageId: 'wamid.1' }));
const sendMediaMessage = vi.fn(async () => ({ messageId: 'wamid.media' }));

// Stub only the senders — the module also exports INTERACTIVE_LIMITS,
// which `interactive.ts` needs for the payload validation covered above.
vi.mock('@/lib/whatsapp/meta-api', async (importOriginal) => ({
  ...(await importOriginal<Record<string, unknown>>()),
  sendTextMessage: vi.fn(async () => ({ messageId: 'wamid.text' })),
  sendTemplateMessage: (...args: unknown[]) =>
    (sendTemplateMessage as unknown as (...a: unknown[]) => unknown)(...args),
  sendMediaMessage: (...args: unknown[]) =>
    (sendMediaMessage as unknown as (...a: unknown[]) => unknown)(...args),
  sendInteractiveButtons: vi.fn(async () => ({ messageId: 'wamid.btn' })),
  sendInteractiveList: vi.fn(async () => ({ messageId: 'wamid.list' })),
}));

vi.mock('@/lib/whatsapp/encryption', () => ({
  decrypt: (v: string) => v,
  encrypt: (v: string) => v,
  isLegacyFormat: () => false,
}));

vi.mock('@/lib/flows/admin-client', () => ({
  // Only used for the best-effort "pause active flow run" write.
  supabaseAdmin: () => ({
    from: () => ({
      update: () => ({
        eq: () => ({ eq: () => ({ eq: async () => ({ error: null }) }) }),
      }),
    }),
  }),
}));

// Mock only `sendManyChatText` — keep the real `ManyChatApiError` class so
// send-message.ts's `instanceof ManyChatApiError` checks still work.
const sendManyChatTextMock = vi.fn(async () => ({ raw: { status: 'success' } }));
vi.mock('@/lib/manychat/api', async (importOriginal) => ({
  ...(await importOriginal<Record<string, unknown>>()),
  sendManyChatText: (...args: unknown[]) =>
    (sendManyChatTextMock as unknown as (...a: unknown[]) => unknown)(...args),
}));

interface CapturedWrites {
  message?: Record<string, unknown>;
  conversation?: Record<string, unknown>;
}

/**
 * Supabase fake covering the tables the send path touches. Each table
 * gets a builder that is both chainable and awaitable, so the same
 * object serves `.single()` lookups and the bare `select().eq().eq()`
 * the template resolver uses.
 */
function sendPathDb(
  templateRows: unknown[],
  captured: CapturedWrites,
  contactOverrides: Record<string, unknown> = {},
  configOverrides: Record<string, unknown> = {},
): SupabaseClient {
  const conversation = {
    id: 'cv-1',
    contact: { id: 'ct-1', phone: '+15551234567', ...contactOverrides },
  };
  const config = {
    id: 'cfg-1',
    phone_number_id: 'pn-1',
    access_token: 'token',
    ...configOverrides,
  };

  return {
    from(table: string) {
      const builder: Record<string, unknown> = {
        select: () => builder,
        eq: () => builder,
        insert: (row: Record<string, unknown>) => {
          if (table === 'messages') captured.message = row;
          return builder;
        },
        update: (row: Record<string, unknown>) => {
          if (table === 'conversations') captured.conversation = row;
          return builder;
        },
        maybeSingle: async () => ({ data: null, error: null }),
        single: async () => {
          if (table === 'conversations') {
            return { data: conversation, error: null };
          }
          if (table === 'whatsapp_config') return { data: config, error: null };
          if (table === 'messages') {
            return { data: { id: 'msg-1' }, error: null };
          }
          return { data: null, error: null };
        },
        // Bare-await result — only message_templates is read this way.
        then: (resolve: (r: { data: unknown[]; error: null }) => unknown) =>
          resolve({
            data: table === 'message_templates' ? templateRows : [],
            error: null,
          }),
      };
      return builder;
    },
  } as unknown as SupabaseClient;
}

const TEMPLATE_ROW = {
  id: 'tpl-1',
  user_id: 'u-1',
  name: 'order_update',
  category: 'Utility',
  language: 'en',
  body_text: 'Your order {{1}} ships on {{2}}',
  created_at: '2026-01-01T00:00:00Z',
};

describe('sendMessageToConversation — template persistence (#483)', () => {
  const manualSendVariants: Array<Omit<SendMessageParams, 'conversationId' | 'senderId'>> = [
    { messageType: 'text', contentText: 'Hello' },
    { messageType: 'image', mediaUrl: 'https://x/picture.jpg' },
    { messageType: 'interactive', interactivePayload: { kind: 'buttons', body: 'Choose', buttons: [{ id: 'yes', title: 'Yes' }] } },
    { messageType: 'template', templateName: 'order_update', templateParams: ['A123', 'Friday'] },
  ];

  it.each(manualSendVariants)('persists the authenticated author for a $messageType manual send', async (params) => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], captured), 'acct-1', {
      conversationId: 'cv-1',
      senderId: 'agent-1',
      ...params,
    });
    expect(captured.message?.sender_id).toBe('agent-1');
  });

  it('stores the substituted body when the caller sends no text', async () => {
    const captured: CapturedWrites = {};
    const result = await sendMessageToConversation(
      sendPathDb([TEMPLATE_ROW], captured),
      'acct-1',
      {
        conversationId: 'cv-1',
        messageType: 'template',
        templateName: 'order_update',
        templateParams: ['A123', 'Friday'],
      }
    );

    expect(result.whatsappMessageId).toBe('wamid.1');
    // Was NULL before the fix — the Inbox rendered an empty bubble.
    expect(captured.message?.content_text).toBe(
      'Your order A123 ships on Friday'
    );
    expect(captured.message?.template_name).toBe('order_update');
    // …and the conversation-list preview reads the body, not '[template]'.
    expect(captured.conversation?.last_message_text).toBe(
      'Your order A123 ships on Friday'
    );
  });

  it('reads body values out of the structured params shape too', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'template',
      templateName: 'order_update',
      templateMessageParams: { body: ['B456', 'Monday'] },
    });
    expect(captured.message?.content_text).toBe(
      'Your order B456 ships on Monday'
    );
  });

  it("does not override the composer's pre-rendered text", async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'template',
      templateName: 'order_update',
      templateParams: ['A123', 'Friday'],
      contentText: 'rendered by the composer',
    });
    expect(captured.message?.content_text).toBe('rendered by the composer');
  });

  it("sends the local row's language when the caller names none", async () => {
    sendTemplateMessage.mockClear();
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'template',
      templateName: 'order_update',
      templateParams: ['A123', 'Friday'],
    });
    // Previously pinned to 'en_US', which matched no row and made Meta
    // reject the send as a missing translation.
    expect(
      (sendTemplateMessage.mock.calls[0] as unknown as [{ language: string }])[0]
        .language
    ).toBe('en');
  });

  it('leaves content_text null when the account has no local template row', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'template',
      templateName: 'never_synced',
      templateParams: ['A123'],
    });
    // Nothing to render from — the bubble falls back to the template
    // name rather than inventing a body.
    expect(captured.message?.content_text).toBeNull();
    expect(captured.conversation?.last_message_text).toBe('[template]');
  });
});

// ============================================================
// IMAGE-header templates: the dashboard must supply a fresh account photo.
// ============================================================

const IMAGE_TEMPLATE_ROW = {
  ...TEMPLATE_ROW,
  id: 'tpl-img',
  name: 'foto_derivacion_pedido',
  language: 'es',
  body_text: 'Adjuntamos la fotografía de tu pedido.',
  header_type: 'image',
  header_media_url: null,
  header_handle: '4::sample-handle',
};

const OWN_PHOTO =
  'https://supabase.test/storage/v1/object/public/chat-media/account-acct-1/1700-foto.jpg';

describe('sendMessageToConversation — IMAGE header template (dashboard guard)', () => {
  const base = {
    conversationId: 'cv-1',
    messageType: 'template',
    templateName: 'foto_derivacion_pedido',
    templateLanguage: 'es',
    requireTemplateImageHeader: true,
  } satisfies SendMessageParams;

  beforeEach(() => {
    sendTemplateMessage.mockClear();
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', 'https://supabase.test');
  });
  afterEach(() => vi.unstubAllEnvs());

  it('valid photo: reaches Meta with headerMediaUrl and persists the sent message', async () => {
    const captured: CapturedWrites = {};
    const result = await sendMessageToConversation(
      sendPathDb([IMAGE_TEMPLATE_ROW], captured),
      'acct-1',
      { ...base, templateMessageParams: { body: [], headerMediaUrl: OWN_PHOTO } }
    );
    expect(result.whatsappMessageId).toBe('wamid.1');
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
    const arg = (sendTemplateMessage.mock.calls[0] as unknown as [{ messageParams: { headerMediaUrl: string } }])[0];
    expect(arg.messageParams.headerMediaUrl).toBe(OWN_PHOTO);
    expect(captured.message?.template_name).toBe('foto_derivacion_pedido');
    expect(captured.message?.status).toBe('sent');
    expect(captured.message?.content_type).toBe('template');
    expect(captured.message?.content_text).toBe(IMAGE_TEMPLATE_ROW.body_text);
    expect(captured.message?.media_url).toBe(OWN_PHOTO);
  });

  it('persists the exact per-send photo instead of an unrelated ordinary media URL', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], captured), 'acct-1', {
      ...base,
      mediaUrl: 'https://other.test/unrelated.jpg',
      templateMessageParams: { body: [], headerMediaUrl: OWN_PHOTO },
    });
    expect(captured.message?.media_url).toBe(OWN_PHOTO);
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
  });

  it('does not associate a URL when Meta sends the supplied media ID instead', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], captured), 'acct-1', {
      ...base,
      templateMessageParams: { body: [], headerMediaId: '1234567890', headerMediaUrl: OWN_PHOTO },
    });
    expect(captured.message?.media_url).toBeNull();
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
  });

  it('leaves history empty for ID-only sends, without changing delivery', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], captured), 'acct-1', {
      ...base,
      templateMessageParams: { body: [], headerMediaId: '1234567890' },
    });
    expect(captured.message?.media_url).toBeNull();
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
  });

  it('does not persist an unverified host when storage configuration is absent', async () => {
    vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', '');
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], captured), 'acct-1', {
      ...base,
      templateMessageParams: { body: [], headerMediaUrl: OWN_PHOTO },
    });
    expect(captured.message?.media_url).toBeNull();
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
  });

  it('does not attach header URLs to text templates or callers without the dashboard flag', async () => {
    const text: CapturedWrites = {};
    const automation: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], text), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'template',
      templateName: 'order_update',
      requireTemplateImageHeader: true,
      templateMessageParams: { body: ['A', 'B'], headerMediaUrl: OWN_PHOTO },
    });
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], automation), 'acct-1', {
      ...base,
      requireTemplateImageHeader: undefined,
      templateMessageParams: { body: [], headerMediaUrl: OWN_PHOTO },
    });
    expect(text.message?.media_url).toBeNull();
    expect(automation.message?.media_url).toBeNull();
    expect(sendTemplateMessage).toHaveBeenCalledTimes(2);
  });

  it('no photo: rejected with 400 BEFORE Meta, nothing persisted', async () => {
    const captured: CapturedWrites = {};
    await expect(
      sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], captured), 'acct-1', {
        ...base,
        templateMessageParams: { body: [] },
      })
    ).rejects.toMatchObject({ status: 400, code: 'image_required' });
    expect(sendTemplateMessage).not.toHaveBeenCalled();
    expect(captured.message).toBeUndefined();
  });

  it.each([
    ['another account', 'https://supabase.test/storage/v1/object/public/chat-media/account-other/x.jpg'],
    ['another bucket', 'https://supabase.test/storage/v1/object/public/flow-media/account-acct-1/x.jpg'],
    ['another host', 'https://evil.test/storage/v1/object/public/chat-media/account-acct-1/x.jpg'],
    ['plain http', 'http://supabase.test/storage/v1/object/public/chat-media/account-acct-1/x.jpg'],
    ['traversal', 'https://supabase.test/storage/v1/object/public/chat-media/account-acct-1/../account-other/x.jpg'],
    ['garbage', 'not a url'],
  ])('invalid URL (%s): rejected before Meta', async (_label, url) => {
    await expect(
      sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], {}), 'acct-1', {
        ...base,
        templateMessageParams: { body: [], headerMediaUrl: url },
      })
    ).rejects.toMatchObject({ status: 400, code: 'image_invalid' });
    expect(sendTemplateMessage).not.toHaveBeenCalled();
  });

  it('invalid Media ID rejected; numeric Media ID accepted', async () => {
    await expect(
      sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], {}), 'acct-1', {
        ...base,
        templateMessageParams: { body: [], headerMediaId: 'abc;drop' },
      })
    ).rejects.toMatchObject({ code: 'image_invalid' });
    expect(sendTemplateMessage).not.toHaveBeenCalled();
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], {}), 'acct-1', {
      ...base,
      templateMessageParams: { body: [], headerMediaId: '1234567890' },
    });
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
  });

  it('uncertain Meta result is surfaced as an error, never retried automatically', async () => {
    sendTemplateMessage.mockRejectedValueOnce(new Error('socket hang up'));
    await expect(
      sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], {}), 'acct-1', {
        ...base,
        templateMessageParams: { body: [], headerMediaUrl: OWN_PHOTO },
      })
    ).rejects.toBeInstanceOf(Error);
    expect(sendTemplateMessage).toHaveBeenCalledTimes(1);
  });

  it('text templates and callers without the flag are unchanged', async () => {
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], {}), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'template',
      templateName: 'order_update',
      requireTemplateImageHeader: true,
      templateParams: ['A', 'B'],
    });
    // Flows / API / order automations: flag unset → no guard, own media rules.
    await sendMessageToConversation(sendPathDb([IMAGE_TEMPLATE_ROW], {}), 'acct-1', {
      ...base,
      requireTemplateImageHeader: undefined,
      templateMessageParams: { body: [] },
    });
    expect(sendTemplateMessage).toHaveBeenCalledTimes(2);
  });
});

// ============================================================
// P0.1 — voice_note passes `voice` through to sendMediaMessage.
// ============================================================

describe('sendMessageToConversation — audio / voice_note pass-through (P0.1)', () => {
  beforeEach(() => {
    sendMediaMessage.mockClear();
  });

  it('passes voice: true to sendMediaMessage when voiceNote is set', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'audio',
      mediaUrl: 'https://x/voice.ogg',
      voiceNote: true,
    });
    expect(sendMediaMessage).toHaveBeenCalledWith(
      expect.objectContaining({ kind: 'audio', link: 'https://x/voice.ogg', voice: true }),
    );
  });

  it('passes voice: false when voiceNote is not set — normal audio unaffected', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'audio',
      mediaUrl: 'https://x/normal.mp3',
    });
    expect(sendMediaMessage).toHaveBeenCalledWith(
      expect.objectContaining({ kind: 'audio', link: 'https://x/normal.mp3', voice: false }),
    );
  });

  it('image/video/document sends are unaffected — voice is always false for them', async () => {
    for (const messageType of ['image', 'video', 'document']) {
      sendMediaMessage.mockClear();
      const captured: CapturedWrites = {};
      await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
        conversationId: 'cv-1',
        messageType,
        mediaUrl: 'https://x/file',
      });
      expect(sendMediaMessage).toHaveBeenCalledWith(
        expect.objectContaining({ voice: false }),
      );
    }
  });
});

// ============================================================
// Outbound transport selection (ManyChat coexistence bridge).
// ============================================================

interface ManyChatCaptured {
  message?: Record<string, unknown>;
  conversation?: Record<string, unknown>;
  linkLookup?: { accountId: string; contactId: string };
}

const MC_CONVERSATION = {
  id: 'cv-mc-1',
  account_id: 'acct-mc',
  contact_id: 'ct-mc-1',
  contact: { id: 'ct-mc-1', phone: '+15559990000' },
};

/**
 * Minimal fake covering only the tables the ManyChat branch touches
 * (conversations, manychat_contact_links, messages) — deliberately NOT
 * whatsapp_config or message_templates, since the whole point of this
 * branch is to never need them.
 */
function manyChatSendDb(opts: {
  conversation?: typeof MC_CONVERSATION | null;
  link?: { manychat_contact_id: string } | null;
  linkError?: { message: string } | null;
  captured: ManyChatCaptured;
}): SupabaseClient {
  const conversation =
    opts.conversation === undefined ? MC_CONVERSATION : opts.conversation;

  return {
    from(table: string) {
      if (table === 'conversations') {
        return {
          select: () => ({
            eq: () => ({
              eq: () => ({
                single: async () =>
                  conversation
                    ? { data: conversation, error: null }
                    : { data: null, error: { message: 'not found' } },
              }),
            }),
          }),
          update: (row: Record<string, unknown>) => ({
            eq: async () => {
              opts.captured.conversation = row;
              return { error: null };
            },
          }),
        };
      }
      if (table === 'manychat_contact_links') {
        return {
          select: () => ({
            eq: (_col: string, accountId: string) => ({
              eq: (_col2: string, contactId: string) => ({
                maybeSingle: async () => {
                  opts.captured.linkLookup = { accountId, contactId };
                  return { data: opts.link ?? null, error: opts.linkError ?? null };
                },
              }),
            }),
          }),
        };
      }
      if (table === 'messages') {
        return {
          insert: (row: Record<string, unknown>) => ({
            select: () => ({
              single: async () => {
                opts.captured.message = row;
                return { data: { id: 'msg-out-1', ...row }, error: null };
              },
            }),
          }),
        };
      }
      throw new Error(`unexpected table: ${table}`);
    },
  } as unknown as SupabaseClient;
}

describe('resolveOutboundTransport(accountId) — per-account scoping', () => {
  const originalTransport = process.env.WHATSAPP_OUTBOUND_TRANSPORT;
  const originalBridgeAccount = process.env.MANYCHAT_INGEST_ACCOUNT_ID;

  afterEach(() => {
    if (originalTransport === undefined) delete process.env.WHATSAPP_OUTBOUND_TRANSPORT;
    else process.env.WHATSAPP_OUTBOUND_TRANSPORT = originalTransport;
    if (originalBridgeAccount === undefined) delete process.env.MANYCHAT_INGEST_ACCOUNT_ID;
    else process.env.MANYCHAT_INGEST_ACCOUNT_ID = originalBridgeAccount;
  });

  it('transport=manychat + accountId === MANYCHAT_INGEST_ACCOUNT_ID → manychat', () => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'manychat';
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-bridge';
    expect(resolveOutboundTransport('acct-bridge')).toBe('manychat');
  });

  it('transport=manychat + a DIFFERENT accountId → meta (never global)', () => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'manychat';
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-bridge';
    expect(resolveOutboundTransport('some-other-account')).toBe('meta');
  });

  it('transport=meta (regardless of accountId) → meta', () => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'meta';
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-bridge';
    expect(resolveOutboundTransport('acct-bridge')).toBe('meta');
  });

  it('transport unset/garbage → meta', () => {
    delete process.env.WHATSAPP_OUTBOUND_TRANSPORT;
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-bridge';
    expect(resolveOutboundTransport('acct-bridge')).toBe('meta');

    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'carrier-pigeon';
    expect(resolveOutboundTransport('acct-bridge')).toBe('meta');
  });

  it('transport=manychat but MANYCHAT_INGEST_ACCOUNT_ID unset → meta for every account', () => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'manychat';
    delete process.env.MANYCHAT_INGEST_ACCOUNT_ID;
    expect(resolveOutboundTransport('acct-bridge')).toBe('meta');
    expect(resolveOutboundTransport('')).toBe('meta');
  });
});

describe('sendMessageToConversation — WHATSAPP_OUTBOUND_TRANSPORT=meta (unchanged behavior)', () => {
  const originalTransport = process.env.WHATSAPP_OUTBOUND_TRANSPORT;
  const originalApiKey = process.env.MANYCHAT_API_KEY;
  const originalBridgeAccount = process.env.MANYCHAT_INGEST_ACCOUNT_ID;

  beforeEach(() => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'meta';
    sendManyChatTextMock.mockClear();
  });

  afterEach(() => {
    if (originalTransport === undefined) delete process.env.WHATSAPP_OUTBOUND_TRANSPORT;
    else process.env.WHATSAPP_OUTBOUND_TRANSPORT = originalTransport;
    if (originalApiKey === undefined) delete process.env.MANYCHAT_API_KEY;
    else process.env.MANYCHAT_API_KEY = originalApiKey;
    if (originalBridgeAccount === undefined) delete process.env.MANYCHAT_INGEST_ACCOUNT_ID;
    else process.env.MANYCHAT_INGEST_ACCOUNT_ID = originalBridgeAccount;
  });

  it('still sends via Meta (sendTemplateMessage) and never touches ManyChat', async () => {
    const captured: CapturedWrites = {};
    const result = await sendMessageToConversation(
      sendPathDb([TEMPLATE_ROW], captured),
      'acct-1',
      {
        conversationId: 'cv-1',
        messageType: 'template',
        templateName: 'order_update',
        templateParams: ['A123', 'Friday'],
      },
    );
    expect(result.whatsappMessageId).toBe('wamid.1');
    expect(sendManyChatTextMock).not.toHaveBeenCalled();
  });
});

describe('sendMessageToConversation — tenancy: manychat transport never leaks to other accounts', () => {
  const originalTransport = process.env.WHATSAPP_OUTBOUND_TRANSPORT;
  const originalApiKey = process.env.MANYCHAT_API_KEY;
  const originalBridgeAccount = process.env.MANYCHAT_INGEST_ACCOUNT_ID;

  beforeEach(() => {
    // Globally "armed" for ManyChat, and MANYCHAT_INGEST_ACCOUNT_ID names
    // a DIFFERENT account than the one this test sends from — this is
    // the exact shape of the bug being fixed: a global env flip must not
    // change transport for an account it wasn't scoped to.
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'manychat';
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-bridge-account';
    process.env.MANYCHAT_API_KEY = 'mc-key-test';
    sendManyChatTextMock.mockClear();
  });

  afterEach(() => {
    if (originalTransport === undefined) delete process.env.WHATSAPP_OUTBOUND_TRANSPORT;
    else process.env.WHATSAPP_OUTBOUND_TRANSPORT = originalTransport;
    if (originalApiKey === undefined) delete process.env.MANYCHAT_API_KEY;
    else process.env.MANYCHAT_API_KEY = originalApiKey;
    if (originalBridgeAccount === undefined) delete process.env.MANYCHAT_INGEST_ACCOUNT_ID;
    else process.env.MANYCHAT_INGEST_ACCOUNT_ID = originalBridgeAccount;
  });

  it('an unrelated account still sends via Meta even while WHATSAPP_OUTBOUND_TRANSPORT=manychat is set', async () => {
    const captured: CapturedWrites = {};
    const result = await sendMessageToConversation(
      sendPathDb([TEMPLATE_ROW], captured),
      // NOT 'acct-bridge-account' — a different account on the same deployment.
      'acct-1',
      {
        conversationId: 'cv-1',
        messageType: 'template',
        templateName: 'order_update',
        templateParams: ['A123', 'Friday'],
      },
    );
    expect(result.whatsappMessageId).toBe('wamid.1');
    expect(sendManyChatTextMock).not.toHaveBeenCalled();
  });
});

describe('sendMessageToConversation — WHATSAPP_OUTBOUND_TRANSPORT=manychat', () => {
  const originalTransport = process.env.WHATSAPP_OUTBOUND_TRANSPORT;
  const originalApiKey = process.env.MANYCHAT_API_KEY;
  const originalBridgeAccount = process.env.MANYCHAT_INGEST_ACCOUNT_ID;

  beforeEach(() => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'manychat';
    // Every test below sends from accountId 'acct-mc' — must match for
    // the manychat branch to activate at all (see the tenancy suite
    // above for the case where it deliberately does NOT match).
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-mc';
    process.env.MANYCHAT_API_KEY = 'mc-key-test';
    sendManyChatTextMock.mockReset();
    sendManyChatTextMock.mockResolvedValue({ raw: { status: 'success' } });
  });

  afterEach(() => {
    if (originalTransport === undefined) delete process.env.WHATSAPP_OUTBOUND_TRANSPORT;
    else process.env.WHATSAPP_OUTBOUND_TRANSPORT = originalTransport;
    if (originalApiKey === undefined) delete process.env.MANYCHAT_API_KEY;
    else process.env.MANYCHAT_API_KEY = originalApiKey;
    if (originalBridgeAccount === undefined) delete process.env.MANYCHAT_INGEST_ACCOUNT_ID;
    else process.env.MANYCHAT_INGEST_ACCOUNT_ID = originalBridgeAccount;
  });

  it('sends a text message through ManyChat and never calls Meta', async () => {
    const captured: ManyChatCaptured = {};
    const result = await sendMessageToConversation(
      manyChatSendDb({
        link: { manychat_contact_id: 'mc-contact-1' },
        captured,
      }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    );

    expect(sendManyChatTextMock).toHaveBeenCalledWith(
      expect.objectContaining({
        apiKey: 'mc-key-test',
        manyChatContactId: 'mc-contact-1',
        text: 'Hola!',
      }),
    );
    expect(result.messageId).toBe('msg-out-1');
    expect(result.whatsappMessageId).toMatch(/^manychat-out:/);
  });

  it('persists exactly one message row, sender_type agent, status sent', async () => {
    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    );

    expect(captured.message).toMatchObject({
      conversation_id: 'cv-mc-1',
      sender_type: 'agent',
      content_type: 'text',
      content_text: 'Hola!',
      status: 'sent',
    });
    expect(String(captured.message?.message_id)).toMatch(/^manychat-out:/);
    // Never Meta's wamid shape.
    expect(String(captured.message?.message_id)).not.toMatch(/^wamid\./);
  });

  it('looks up the mapping scoped to BOTH account_id and contact_id', async () => {
    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    );
    expect(captured.linkLookup).toEqual({ accountId: 'acct-mc', contactId: 'ct-mc-1' });
  });

  it('does not send when no mapping exists for this contact (no fallback to Meta)', async () => {
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: null, captured }),
        'acct-mc',
        { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
      ),
    ).rejects.toMatchObject({ code: 'manychat_contact_not_linked' });

    expect(sendManyChatTextMock).not.toHaveBeenCalled();
    expect(captured.message).toBeUndefined();
  });

  it('a mapping row from another account is invisible — the lookup itself is account-scoped', async () => {
    // The fake DB always filters by the accountId/contactId passed to
    // .eq() — simulate "another account's mapping" by returning null,
    // exactly what a real account_id-scoped query would do for a link
    // that belongs to a different account.
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: null, captured }),
        'acct-mc',
        { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
      ),
    ).rejects.toMatchObject({ code: 'manychat_contact_not_linked' });
    // Proves tenancy: the lookup was scoped to THIS account, not run
    // account-agnostically.
    expect(captured.linkLookup?.accountId).toBe('acct-mc');
  });

  it('errors before sending when MANYCHAT_API_KEY is missing', async () => {
    delete process.env.MANYCHAT_API_KEY;
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
        'acct-mc',
        { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
      ),
    ).rejects.toMatchObject({ code: 'manychat_not_configured', status: 503 });

    expect(sendManyChatTextMock).not.toHaveBeenCalled();
    expect(captured.message).toBeUndefined();
  });

  it.each([401, 403, 429, 500])(
    'does not persist a message when ManyChat responds %i',
    async (status) => {
      sendManyChatTextMock.mockRejectedValue(
        new ManyChatApiError(status, `ManyChat error ${status}`),
      );
      const captured: ManyChatCaptured = {};
      await expect(
        sendMessageToConversation(
          manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
          'acct-mc',
          { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
        ),
      ).rejects.toMatchObject({ code: 'manychat_error', status: 502 });

      expect(captured.message).toBeUndefined();
    },
  );

  it('rejects template messages — no fallback to Meta', async () => {
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
        'acct-mc',
        { conversationId: 'cv-mc-1', messageType: 'template', templateName: 'order_update' },
      ),
    ).rejects.toMatchObject({ code: 'manychat_unsupported_type' });
    expect(sendManyChatTextMock).not.toHaveBeenCalled();
    expect(captured.message).toBeUndefined();
  });

  it('rejects media messages — no fallback to Meta', async () => {
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
        'acct-mc',
        { conversationId: 'cv-mc-1', messageType: 'image', mediaUrl: 'https://x/y.jpg' },
      ),
    ).rejects.toMatchObject({ code: 'manychat_unsupported_type' });
    expect(sendManyChatTextMock).not.toHaveBeenCalled();
  });

  it('rejects interactive messages — no fallback to Meta', async () => {
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
        'acct-mc',
        {
          conversationId: 'cv-mc-1',
          messageType: 'interactive',
          interactivePayload: { kind: 'buttons', body: 'Pick one', buttons: [{ id: 'a', title: 'A' }] },
        },
      ),
    ).rejects.toMatchObject({ code: 'manychat_unsupported_type' });
    expect(sendManyChatTextMock).not.toHaveBeenCalled();
  });

  it('updates last_message_text/last_message_at and pauses active flow runs, same as the Meta path', async () => {
    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    );
    expect(captured.conversation).toMatchObject({ last_message_text: 'Hola!' });
    expect(captured.conversation?.last_message_at).toBeTruthy();
    // Flow-pause goes through the mocked @/lib/flows/admin-client, which
    // always resolves { error: null } — reaching it without throwing is
    // the signal the best-effort pause step ran.
  });

  it('never logs MANYCHAT_API_KEY, even when ManyChat rejects the send', async () => {
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});
    sendManyChatTextMock.mockRejectedValue(new ManyChatApiError(401, 'unauthorized'));

    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    ).catch(() => {});

    const logged = [...errorSpy.mock.calls, ...warnSpy.mock.calls]
      .flat()
      .map((a) => (typeof a === 'string' ? a : JSON.stringify(a)))
      .join('\n');
    expect(logged).not.toContain('mc-key-test');

    errorSpy.mockRestore();
    warnSpy.mockRestore();
  });
});

// ============================================================
// A human agent's manual send clears the "needs human attention"
// marker (ai_handoff_summary), but never re-enables the bot
// (ai_autoreply_disabled stays untouched) — that requires the explicit
// "Resume AI" flow. See src/lib/ai/handoff.ts / auto-reply.ts for how
// the marker gets set in the first place.
// ============================================================
describe('sendMessageToConversation — a successful manual send clears ai_handoff_summary (Meta path)', () => {
  it('clears ai_handoff_summary after the send is confirmed and persisted', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'text',
      contentText: 'On it — let me check that for you.',
    });
    expect(captured.conversation).toMatchObject({ ai_handoff_summary: null });
  });

  it('clears unread_count only for an explicit manual_reply', async () => {
    const manual: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], manual), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'text',
      contentText: 'Respuesta del asesor',
      origin: 'manual_reply',
    });
    expect(manual.conversation).toMatchObject({ unread_count: 0 });

    const automated: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], automated), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'text',
      contentText: 'Respuesta automatizada',
      origin: 'automated',
    });
    expect(automated.conversation).not.toHaveProperty('unread_count');
  });

  it('manual operational sends can preserve unread_count explicitly', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'text',
      contentText: 'Aviso operativo',
      origin: 'manual_reply',
      markConversationRead: false,
    });
    expect(captured.conversation).not.toHaveProperty('unread_count');
  });

  it('does NOT set ai_autoreply_disabled — the human keeps ownership until an explicit Resume AI', async () => {
    const captured: CapturedWrites = {};
    await sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
      conversationId: 'cv-1',
      messageType: 'text',
      contentText: 'On it — let me check that for you.',
    });
    expect(captured.conversation).not.toHaveProperty('ai_autoreply_disabled');
  });

  it('does NOT clear the summary when the Meta send fails', async () => {
    const { sendTextMessage } = await import('@/lib/whatsapp/meta-api');
    (sendTextMessage as ReturnType<typeof vi.fn>).mockRejectedValueOnce(
      new Error('Meta API error: 500'),
    );
    const captured: CapturedWrites = {};
    await expect(
      sendMessageToConversation(sendPathDb([], captured), 'acct-1', {
        conversationId: 'cv-1',
        messageType: 'text',
        contentText: 'On it — let me check that for you.',
      }),
    ).rejects.toThrow();
    // The conversation update (which carries the clear) never ran.
    expect(captured.conversation).toBeUndefined();
  });
});

describe('sendMessageToConversation — a successful manual send clears ai_handoff_summary (ManyChat path)', () => {
  const originalTransport = process.env.WHATSAPP_OUTBOUND_TRANSPORT;
  const originalApiKey = process.env.MANYCHAT_API_KEY;
  const originalBridgeAccount = process.env.MANYCHAT_INGEST_ACCOUNT_ID;

  beforeEach(() => {
    process.env.WHATSAPP_OUTBOUND_TRANSPORT = 'manychat';
    process.env.MANYCHAT_INGEST_ACCOUNT_ID = 'acct-mc';
    process.env.MANYCHAT_API_KEY = 'mc-key-test';
    sendManyChatTextMock.mockReset();
    sendManyChatTextMock.mockResolvedValue({ raw: { status: 'success' } });
  });

  afterEach(() => {
    if (originalTransport === undefined) delete process.env.WHATSAPP_OUTBOUND_TRANSPORT;
    else process.env.WHATSAPP_OUTBOUND_TRANSPORT = originalTransport;
    if (originalApiKey === undefined) delete process.env.MANYCHAT_API_KEY;
    else process.env.MANYCHAT_API_KEY = originalApiKey;
    if (originalBridgeAccount === undefined) delete process.env.MANYCHAT_INGEST_ACCOUNT_ID;
    else process.env.MANYCHAT_INGEST_ACCOUNT_ID = originalBridgeAccount;
  });

  it('clears ai_handoff_summary after the send is confirmed and persisted', async () => {
    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    );
    expect(captured.conversation).toMatchObject({ ai_handoff_summary: null });
  });

  it('clears unread_count only for an explicit manual_reply', async () => {
    const manual: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured: manual }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Respuesta del asesor', origin: 'manual_reply' },
    );
    expect(manual.conversation).toMatchObject({ unread_count: 0 });

    const automated: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured: automated }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Respuesta automatizada', origin: 'automated' },
    );
    expect(automated.conversation).not.toHaveProperty('unread_count');
  });

  it('manual operational sends can preserve unread_count explicitly', async () => {
    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      {
        conversationId: 'cv-mc-1',
        messageType: 'text',
        contentText: 'Aviso operativo',
        origin: 'manual_reply',
        markConversationRead: false,
      },
    );
    expect(captured.conversation).not.toHaveProperty('unread_count');
  });

  it('does NOT set ai_autoreply_disabled', async () => {
    const captured: ManyChatCaptured = {};
    await sendMessageToConversation(
      manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
      'acct-mc',
      { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
    );
    expect(captured.conversation).not.toHaveProperty('ai_autoreply_disabled');
  });

  it('does NOT clear the summary when the ManyChat send fails', async () => {
    sendManyChatTextMock.mockRejectedValueOnce(new ManyChatApiError(500, 'ManyChat error 500'));
    const captured: ManyChatCaptured = {};
    await expect(
      sendMessageToConversation(
        manyChatSendDb({ link: { manychat_contact_id: 'mc-contact-1' }, captured }),
        'acct-mc',
        { conversationId: 'cv-mc-1', messageType: 'text', contentText: 'Hola!' },
      ),
    ).rejects.toMatchObject({ code: 'manychat_error' });
    expect(captured.conversation).toBeUndefined();
  });
});

describe('the bot/AI send path (src/lib/ai/send.ts) never clears ai_handoff_summary through this code', () => {
  it('src/lib/ai/send.ts never references ai_handoff_summary at all', async () => {
    // Structural guarantee, not a mock assertion: the AI auto-reply /
    // handoff-notice sender is a separate module (src/lib/ai/send.ts,
    // covered by send.test.ts) whose only conversation write is
    // last_message_text/last_message_at (see send.test.ts, "updates
    // last_message_text and last_message_at"). This asserts it doesn't
    // even mention the column, so a future edit can't accidentally wire
    // a bot/AI send into clearing the "needs human attention" marker —
    // only a confirmed HUMAN send (this file) may do that.
    const fs = await import('node:fs/promises');
    const path = await import('node:path');
    const source = await fs.readFile(
      path.join(process.cwd(), 'src/lib/ai/send.ts'),
      'utf8',
    );
    expect(source).not.toContain('ai_handoff_summary');
  });
});

// ============================================================
// P0 — BLOQUEO INTERNO DE CONTACTOS. Blocked check must run before
// ANY transport (Meta or ManyChat) and before any persistence — this
// is the shared core every manual/public-API send goes through.
// ============================================================
describe('sendMessageToConversation — blocked contact (P0 contact blocking)', () => {
  it('refuses a text send with a stable code, before Meta is called', async () => {
    sendTemplateMessage.mockClear();
    const captured: CapturedWrites = {};
    await expect(
      sendMessageToConversation(
        sendPathDb([], captured, { blocked: true }),
        'acct-1',
        { conversationId: 'cv-1', messageType: 'text', contentText: 'hi' },
      ),
    ).rejects.toMatchObject({ code: 'contact_blocked', status: 409 });
    expect(captured.message).toBeUndefined();
  });

  it('refuses a media send', async () => {
    sendMediaMessage.mockClear();
    const captured: CapturedWrites = {};
    await expect(
      sendMessageToConversation(
        sendPathDb([], captured, { blocked: true }),
        'acct-1',
        {
          conversationId: 'cv-1',
          messageType: 'image',
          mediaUrl: 'https://cdn.example.com/pic.jpg',
        },
      ),
    ).rejects.toMatchObject({ code: 'contact_blocked' });
    expect(sendMediaMessage).not.toHaveBeenCalled();
  });

  it('refuses a template send', async () => {
    sendTemplateMessage.mockClear();
    const captured: CapturedWrites = {};
    await expect(
      sendMessageToConversation(
        sendPathDb([TEMPLATE_ROW], captured, { blocked: true }),
        'acct-1',
        {
          conversationId: 'cv-1',
          messageType: 'template',
          templateName: 'order_update',
          templateParams: ['A123', 'Friday'],
        },
      ),
    ).rejects.toMatchObject({ code: 'contact_blocked' });
    expect(sendTemplateMessage).not.toHaveBeenCalled();
  });

  it('refuses a voice note send', async () => {
    sendMediaMessage.mockClear();
    const captured: CapturedWrites = {};
    await expect(
      sendMessageToConversation(
        sendPathDb([], captured, { blocked: true }),
        'acct-1',
        {
          conversationId: 'cv-1',
          messageType: 'audio',
          mediaUrl: 'https://cdn.example.com/voice.ogg',
          voiceNote: true,
        },
      ),
    ).rejects.toMatchObject({ code: 'contact_blocked' });
    expect(sendMediaMessage).not.toHaveBeenCalled();
  });

  it('a non-blocked contact still sends normally (no false positive)', async () => {
    const captured: CapturedWrites = {};
    const result = await sendMessageToConversation(
      sendPathDb([], captured, { blocked: false }),
      'acct-1',
      { conversationId: 'cv-1', messageType: 'text', contentText: 'hi' },
    );
    expect(result.whatsappMessageId).toBeTruthy();
  });
});

// ============================================================
// Meta's new account model: the account's messaging_account_id reaches EVERY manual/API sender (billing goes to the account that was chosen),
// and an account without one passes nothing, so its payload stays what it was.
// ============================================================

describe('sendMessageToConversation — messaging_account_id', async () => {
  const metaApi = await import('@/lib/whatsapp/meta-api');
  const MA = '1111111111111111';
  const variants: Array<[string, Omit<SendMessageParams, 'conversationId' | 'senderId'>, () => { mock: { calls: unknown[][] } }]> = [
    ['text', { messageType: 'text', contentText: 'Hola' }, () => metaApi.sendTextMessage as never],
    ['image', { messageType: 'image', mediaUrl: 'https://x/p.jpg' }, () => sendMediaMessage as never],
    ['audio', { messageType: 'audio', mediaUrl: 'https://x/a.ogg' }, () => sendMediaMessage as never],
    ['template', { messageType: 'template', templateName: 'order_update', templateParams: ['A', 'B'] }, () => sendTemplateMessage as never],
    ['buttons', { messageType: 'interactive', interactivePayload: { kind: 'buttons', body: 'Elige', buttons: [{ id: 'y', title: 'Si' }] } }, () => metaApi.sendInteractiveButtons as never],
    ['list', { messageType: 'interactive', interactivePayload: { kind: 'list', body: 'Elige', button_label: 'Ver', sections: [{ title: 'S', rows: [{ id: 'r', title: 'R' }] }] } }, () => metaApi.sendInteractiveList as never],
  ];

  it.each(variants)('%s: passes the account\'s messaging_account_id to the sender', async (_n, params, sender) => {
    const captured: CapturedWrites = {};
    const s = sender();
    s.mock.calls.length = 0;
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], captured, {}, { messaging_account_id: MA }), 'acct-1', { conversationId: 'cv-1', senderId: 'agent-1', ...params });
    expect(s.mock.calls).toHaveLength(1);
    expect((s.mock.calls[0][0] as { messagingAccountId?: string }).messagingAccountId).toBe(MA);
  });

  it.each(variants)('%s: an account without one passes nothing (legacy payload)', async (_n, params, sender) => {
    const captured: CapturedWrites = {};
    const s = sender();
    s.mock.calls.length = 0;
    await sendMessageToConversation(sendPathDb([TEMPLATE_ROW], captured), 'acct-1', { conversationId: 'cv-1', senderId: 'agent-1', ...params });
    expect(s.mock.calls).toHaveLength(1);
    expect((s.mock.calls[0][0] as { messagingAccountId?: string | null }).messagingAccountId ?? null).toBeNull();
  });
});
