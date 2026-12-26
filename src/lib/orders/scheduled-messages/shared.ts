// ORDER-SCHEDULED-MSG-01: what the server and the browser share. No I/O.
//
// Times are captured and shown as America/Lima wall-clock time, whatever the browser's zone is. Peru has no daylight saving
// time, so the offset is a constant -05:00 (same rule as lib/orders/payload.ts).

export const LIMA_OFFSET = '-05:00'
export const MAX_BODY_LENGTH = 4096
/** Below the 10 MB request-body limit of the Next middleware, and far above a five-minute voice note. */
export const MAX_AUDIO_BYTES = 8 * 1024 * 1024
export const MIN_LEAD_MS = 60_000
export const MAX_AHEAD_MS = 90 * 24 * 3600_000

export type ScheduledStatus = 'scheduled' | 'sending' | 'sent' | 'cancelled' | 'not_sent' | 'uncertain'

export interface ScheduledMessageView {
  id: string
  kind: 'text' | 'audio'
  body: string | null
  voice: boolean
  audio_available: boolean
  send_at: string
  status: ScheduledStatus
  reason: string | null
  failure_detail: string | null
  version: number
  created_by_name: string
}

export interface ScheduledMessagesPayload {
  enabled: boolean
  messages: ScheduledMessageView[]
  /** Why nothing can be scheduled for this contact, or null. */
  blocked: 'recipient_without_phone' | 'recipient_hidden_not_authorized' | 'contact_blocked' | null
  /** Until when a free-form message can be sent if the customer does not write again. Null: already closed. */
  window_closes_at: string | null
  order_cancelled: boolean
}

/** "2026-12-24T10:00" typed as Lima time -> ISO instant. Null when it is not a real date and time. */
export function limaLocalToIso(value: string): string | null {
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})$/.exec(value)
  if (!match) return null
  const ms = Date.parse(`${value}:00${LIMA_OFFSET}`)
  if (!Number.isFinite(ms)) return null
  return isoToLimaLocal(new Date(ms).toISOString()) === value ? new Date(ms).toISOString() : null
}

/** ISO instant -> the value of a datetime-local input, in Lima time. */
export function isoToLimaLocal(iso: string): string {
  const ms = Date.parse(iso)
  return Number.isFinite(ms) ? new Date(ms - 5 * 3600_000).toISOString().slice(0, 16) : ''
}

export function formatLima(iso: string): string {
  const ms = Date.parse(iso)
  if (!Number.isFinite(ms)) return ''
  return new Intl.DateTimeFormat('es-PE', {
    timeZone: 'America/Lima', weekday: 'short', day: 'numeric', month: 'short', year: 'numeric', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
  }).format(ms)
}

export const STATUS_LABEL: Record<ScheduledStatus, string> = {
  scheduled: 'Programado',
  sending: 'Enviando',
  sent: 'Enviado',
  cancelled: 'Cancelado',
  not_sent: 'No enviado',
  uncertain: 'Por confirmar',
}

const REASON_LABEL: Record<string, string> = {
  window_closed: 'Ventana de WhatsApp cerrada',
  late: 'Pasó la hora sin poder enviarlo (más de 15 minutos de atraso)',
  feature_disabled: 'La función estaba desactivada a la hora programada',
  author_not_member: 'Quien lo programó ya no pertenece a la cuenta',
  contact_blocked: 'El contacto está bloqueado',
  bsuid_send_blocked: 'El contacto tiene el número oculto y este envío no estaba autorizado',
  meta_rejected: 'WhatsApp rechazó el mensaje',
  meta_rate_limited: 'WhatsApp limitó los envíos; no se pudo reintentar a tiempo',
  delivery_failed: 'WhatsApp no lo entregó',
  preparation_failed: 'No se pudo preparar el envío',
  whatsapp_not_configured: 'WhatsApp no está configurado',
  manychat_unsupported_type: 'El canal actual no admite audio',
  send_interrupted: 'El proceso se interrumpió durante el envío',
  send_unconfirmed: 'No se sabe si WhatsApp lo recibió',
}

export function reasonLabel(status: ScheduledStatus, reason: string | null): string | null {
  if (status === 'uncertain') return `${REASON_LABEL[reason ?? ''] ?? REASON_LABEL.send_unconfirmed}. Revisa el chat antes de escribir de nuevo.`
  if (status === 'scheduled') return reason ? 'Se volverá a intentar' : null
  if (status !== 'not_sent' || !reason) return null
  return REASON_LABEL[reason] ?? 'No se pudo enviar'
}
