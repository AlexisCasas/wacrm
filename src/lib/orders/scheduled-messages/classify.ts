// What a failure of the send core means. `not_sent`: WhatsApp certainly did not accept it. `retry`: certainly not, and trying
// again shortly can work. `uncertain`: it may have gone out, so it is never sent again.
import { MetaApiError } from '@/lib/whatsapp/meta-api'
import { SendMessageError } from '@/lib/whatsapp/send-message'

export type SendVerdict = { outcome: 'not_sent' | 'retry' | 'uncertain'; reason: string; detail: string | null }

/** Meta's throttling answers: refused before anything was accepted (same list as the pickup reminders). */
const RATE_LIMITED = new Set([80007, 130429, 131056, 133016])
/** Meta's "something went wrong" answers, which do not say whether the message was taken. */
const AMBIGUOUS = new Set([1, 2, 131000])
const REFUSED_BEFORE_SENDING = new Set([
  'bad_request', 'not_found', 'contact_blocked', 'bsuid_send_blocked', 'whatsapp_not_configured',
  'manychat_unsupported_type', 'manychat_not_configured', 'manychat_contact_not_linked',
])

export function classifyScheduledSendError(error: unknown): SendVerdict {
  const uncertain: SendVerdict = { outcome: 'uncertain', reason: 'send_unconfirmed', detail: null }
  if (!(error instanceof SendMessageError)) return uncertain
  if (error.code === 'meta_error') {
    const cause = (error as { cause?: unknown }).cause
    // Only a real non-2xx answer of Meta proves a rejection. A network failure or an unreadable answer proves nothing.
    if (!(cause instanceof MetaApiError) || !cause.httpStatus || cause.httpStatus >= 500) return uncertain
    const detail = `${cause.code ? `${cause.code}: ` : ''}${cause.message}`.slice(0, 300)
    if (cause.code !== undefined && AMBIGUOUS.has(cause.code)) return uncertain
    if (cause.code !== undefined && RATE_LIMITED.has(cause.code)) return { outcome: 'retry', reason: 'meta_rate_limited', detail }
    if (cause.code === 131047) return { outcome: 'not_sent', reason: 'window_closed', detail }
    return { outcome: 'not_sent', reason: 'meta_rejected', detail }
  }
  // Everything else raised before the request leaves; `db_error` and `manychat_error` can come after it did.
  // The reason has its own wording on screen; the technical message is not shown.
  if (error.code === 'bsuid_send_blocked') return { outcome: 'not_sent', reason: error.code, detail: null }
  if (REFUSED_BEFORE_SENDING.has(error.code)) return { outcome: 'not_sent', reason: error.code, detail: error.message.slice(0, 300) }
  return uncertain
}
