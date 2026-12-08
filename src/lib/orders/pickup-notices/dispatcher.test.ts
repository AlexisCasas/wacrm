// Fase 3 · F3-02B: the sender against a SIMULATED database and a SIMULATED WhatsApp. No network, nothing real.
import { beforeEach, describe, expect, it, vi } from 'vitest'

vi.mock('@/lib/whatsapp/template-body', () => ({ resolveTemplateRow: vi.fn() }))
vi.mock('@/lib/whatsapp/send-message', async (original) => ({
  ...(await original<typeof import('@/lib/whatsapp/send-message')>()),
  sendMessageToConversation: vi.fn(() => {
    throw new Error('the real send core must never run in a test')
  }),
}))

import { SendMessageError } from '@/lib/whatsapp/send-message'
import { resolveTemplateRow } from '@/lib/whatsapp/template-body'

import { classifyNoticeError, dispatchPickupNotices, pickupNoticeSendServerEnabled } from './dispatcher'

const ON = { F3_PICKUP_NOTICES_SEND_ENABLED: 'true' }
const NOTICE = { id: 'n1', account_id: 'acc', order_id: 'o1', conversation_id: 'conv', template_name: 'qa_recojo', template_language: 'es', template_params: ['customer_name'], claim_token: 'tok', attempt: 1 }

function fakeAdmin(options: { mark?: unknown; orderError?: boolean; claimed?: unknown[] } = {}) {
  const calls: Array<{ fn: string; args: Record<string, unknown> }> = []
  const order = { id: 'o1', customer_name: 'Cliente Sintetico', product: 'Prod', quantity: 1, price: 10, destination: 'Lima', seller_name: 'S' }
  const query = (data: unknown, error: unknown = null) => {
    const q: Record<string, unknown> = {}
    for (const m of ['select', 'eq']) q[m] = () => q
    q.maybeSingle = async () => ({ data, error })
    q.order = async () => ({ data: [], error: null })
    return q
  }
  const admin = {
    from: (table: string) => (table === 'order_confirmations' ? query(options.orderError ? null : order, options.orderError ? { code: 'X' } : null) : query(null)),
    rpc: async (fn: string, args: Record<string, unknown>) => {
      calls.push({ fn, args })
      if (fn === 'claim_shalom_pickup_notices') return { data: options.claimed ?? [NOTICE], error: null }
      if (fn === 'mark_shalom_pickup_notice_sending') return { data: options.mark ?? { ok: true }, error: null }
      return { data: { ok: true, status: args.p_retryable && (args.p_next_attempt_at ?? null) ? 'pending' : args.p_outcome }, error: null }
    },
  }
  const finished = () => calls.find((c) => c.fn === 'finish_shalom_pickup_notice')?.args
  return { admin: admin as never, calls, finished }
}

const sent = { messageId: 'row-1', whatsappMessageId: 'wamid.synthetic' }

beforeEach(() => {
  vi.mocked(resolveTemplateRow).mockResolvedValue({ row: { status: 'APPROVED', body_text: 'Hola {{1}}' } as never, malformed: false, language: 'es' })
})

describe('real sending is blocked by default', () => {
  it('only the exact value "true" opens it', () => {
    expect(pickupNoticeSendServerEnabled({})).toBe(false)
    expect(pickupNoticeSendServerEnabled({ F3_PICKUP_NOTICES_SEND_ENABLED: '1' })).toBe(false)
    expect(pickupNoticeSendServerEnabled(ON)).toBe(true)
  })

  it('without it nothing is even claimed', async () => {
    const { admin, calls } = fakeAdmin()
    const sendMessage = vi.fn()
    expect(await dispatchPickupNotices(admin, 'acc', { env: {}, sendMessage })).toMatchObject({ claimed: 0, sent: 0 })
    expect(calls).toEqual([])
    expect(sendMessage).not.toHaveBeenCalled()
  })
})

describe('one claimed notice, simulated WhatsApp', () => {
  it('sends the approved template to the order chat and records what was sent', async () => {
    const { admin, finished, calls } = fakeAdmin()
    const sendMessage = vi.fn().mockResolvedValue(sent)
    expect(await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage })).toMatchObject({ claimed: 1, sent: 1, errors: 0 })
    expect(sendMessage).toHaveBeenCalledTimes(1)
    expect(sendMessage.mock.calls[0][2]).toMatchObject({ conversationId: 'conv', messageType: 'template', templateName: 'qa_recojo', templateLanguage: 'es', templateParams: ['Cliente Sintetico'], origin: 'automated' })
    expect(finished()).toMatchObject({ p_outcome: 'sent', p_wamid: 'wamid.synthetic', p_message_row: 'row-1', p_variables: ['Cliente Sintetico'] })
    // the last check happens before the send
    expect(calls.map((c) => c.fn)).toEqual(['claim_shalom_pickup_notices', 'mark_shalom_pickup_notice_sending', 'finish_shalom_pickup_notice'])
  })

  it('sends nothing when the last check says it no longer applies', async () => {
    const { admin, finished } = fakeAdmin({ mark: { ok: false, reason: 'excluded' } })
    const sendMessage = vi.fn()
    expect(await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage })).toMatchObject({ held: 1, sent: 0 })
    expect(sendMessage).not.toHaveBeenCalled()
    expect(finished()).toBeUndefined()
  })

  it.each([
    ['PENDING', 'es'],
    ['REJECTED', 'es'],
    ['APPROVED', 'es_PE'],
  ])('sends nothing with a %s template (%s)', async (status, language) => {
    vi.mocked(resolveTemplateRow).mockResolvedValue({ row: { status } as never, malformed: false, language })
    const { admin, finished } = fakeAdmin()
    const sendMessage = vi.fn()
    await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage })
    expect(sendMessage).not.toHaveBeenCalled()
    expect(finished()).toMatchObject({ p_outcome: 'failed', p_error_code: 'template_not_approved', p_retryable: false })
  })

  it('Meta rejecting the template is permanent: no next attempt', async () => {
    const { admin, finished } = fakeAdmin()
    const sendMessage = vi.fn().mockRejectedValue(new SendMessageError('meta_error', 'Meta API error: (#132001) Template name does not exist in the translation', 502))
    expect(await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage })).toMatchObject({ failed: 1, retried: 0 })
    expect(finished()).toMatchObject({ p_outcome: 'failed', p_error_code: 'meta_rejected', p_retryable: false, p_next_attempt_at: null })
  })

  it('a rate limit is transient: queued again with backoff', async () => {
    const { admin, finished } = fakeAdmin()
    const now = new Date('2026-07-14T14:00:00Z')
    const sendMessage = vi.fn().mockRejectedValue(new SendMessageError('meta_error', 'Meta API error: (#130429) Rate limit hit', 502))
    expect(await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage, now: () => now })).toMatchObject({ retried: 1 })
    expect(finished()).toMatchObject({ p_retryable: true, p_next_attempt_at: '2026-07-14T14:05:00.000Z', p_max_attempts: 3 })
  })

  it('a lost answer is doubtful and never retried', async () => {
    const { admin, finished } = fakeAdmin()
    const sendMessage = vi.fn().mockRejectedValue(new SendMessageError('meta_error', 'Meta API error: fetch failed', 502))
    expect(await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage })).toMatchObject({ uncertain: 1 })
    expect(finished()).toMatchObject({ p_outcome: 'uncertain', p_retryable: false, p_next_attempt_at: null })
    expect(sendMessage).toHaveBeenCalledTimes(1)
  })

  it('a failed read of the order happens before Meta and is retried', async () => {
    const { admin, finished } = fakeAdmin({ orderError: true })
    const sendMessage = vi.fn()
    await dispatchPickupNotices(admin, 'acc', { env: ON, sendMessage })
    expect(sendMessage).not.toHaveBeenCalled()
    expect(finished()).toMatchObject({ p_error_code: 'lookup_failed', p_retryable: true })
  })
})

describe('error classification', () => {
  it('anything unknown is doubtful', () => {
    expect(classifyNoticeError(new Error('boom'))).toMatchObject({ outcome: 'uncertain', retryable: false })
    expect(classifyNoticeError(new SendMessageError('meta_error', 'Meta API error: rate limit but fetch failed', 502))).toMatchObject({ outcome: 'uncertain', retryable: false })
  })
})
