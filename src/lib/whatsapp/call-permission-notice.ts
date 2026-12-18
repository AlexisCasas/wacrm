/**
 * A customer's answer to a call permission (`interactive.call_permission_reply`) arrives on the messages webhook but is
 * not something they wrote: Meta also sends it on its own when they call the business. It is stored as an inbox notice,
 * marked in `messages.interactive_reply_id`, and never dispatched to Flows, automations, AI or external webhooks.
 * Client-safe: the Inbox imports it too.
 */
const PREFIX = 'call_permission:'

export type CallPermissionNoticeKind = 'automatic' | 'accepted' | 'rejected' | 'unknown'

/** Stored text, for readers that do not translate the marker (public API, reply quotes). */
const TEXT: Record<CallPermissionNoticeKind, string> = {
  automatic: 'Permiso de llamada concedido automáticamente',
  accepted: 'El cliente autorizó las llamadas',
  rejected: 'El cliente rechazó las llamadas',
  unknown: 'Respuesta sobre permiso de llamada',
}

/** PostgREST `.or()` filter that keeps every message except these notices. */
export const NOT_CALL_PERMISSION_NOTICE = `interactive_reply_id.is.null,interactive_reply_id.not.like."${PREFIX}*"`

export function buildCallPermissionNotice(reply: { response?: string; response_source?: string } | undefined) {
  const kind: CallPermissionNoticeKind =
    reply?.response === 'reject'
      ? 'rejected'
      : reply?.response !== 'accept'
        ? 'unknown'
        : reply.response_source === 'automatic'
          ? 'automatic'
          : 'accepted'
  return { marker: `${PREFIX}${kind}`, text: TEXT[kind] }
}

export function callPermissionNoticeKind(message: { interactive_reply_id?: string | null }): CallPermissionNoticeKind | null {
  const marker = message.interactive_reply_id
  if (!marker?.startsWith(PREFIX)) return null
  const kind = marker.slice(PREFIX.length)
  return kind === 'automatic' || kind === 'accepted' || kind === 'rejected' ? kind : 'unknown'
}
