// Operator-facing messages for the manual-carrier receipt send and the manual
// packaging start. Pure and free of IDs or internals: they map only the
// documented `error` codes the routes return. Nothing here changes what a
// route does; it only stops the UI collapsing every non-OK response into one
// generic text.

export interface ManualCarrierFailure {
  status: number
  body?: { error?: string; dispatch_id?: unknown }
}

/** True only when the response proves that no dispatch row was claimed, so no
 * WhatsApp message could have left. Network failures (status 0), 5xx (except
 * the pre-claim storage link failure) and anything carrying a dispatch id keep
 * the send blocked: the ledger must be reviewed first. */
export function receiptSendNothingSent(failure: ManualCarrierFailure): boolean {
  if (failure.status === 0 || failure.body?.dispatch_id !== undefined) return false
  if (failure.status >= 400 && failure.status < 500) return true
  return failure.body?.error === 'document_link_failed'
}

const RECEIPT_SEND: Record<string, string> = {
  manual_receipt_send_not_enabled: 'El envío de boletas por WhatsApp todavía no está habilitado. No se envió nada.',
  manual_mode_required: 'Este pedido no está en seguimiento manual. No se envió nada.',
  document_not_found: 'La boleta ya no está disponible. No se envió nada.',
  invalid_document_type: 'El tipo de archivo de la boleta no se puede enviar. No se envió nada.',
  order_without_conversation: 'El pedido no tiene una conversación de WhatsApp asociada. No se envió nada.',
  conversation_forbidden: 'No tienes acceso a la conversación de este pedido. No se envió nada.',
  document_link_failed: 'No se pudo preparar el archivo. No se envió nada; puedes reintentar en un momento.',
  forbidden: 'No tienes permiso para enviar boletas. No se envió nada.',
  rate_limited: 'Demasiados intentos seguidos. Espera un minuto y reintenta. No se envió nada.',
  dispatch_open: 'Ya hay un envío en curso para esta boleta. Revisa el historial antes de reintentar.',
  send_uncertain: 'No se pudo confirmar si el cliente recibió la boleta. Revisa el historial antes de volver a intentar; no se reenviará automáticamente.',
  send_failed: 'WhatsApp rechazó el envío. Revisa el historial antes de volver a intentar.',
}

export function receiptSendMessage(failure: ManualCarrierFailure): string {
  const code = failure.body?.error ?? ''
  if (failure.status === 429) return RECEIPT_SEND.rate_limited
  if (failure.status === 403 && !RECEIPT_SEND[code]) return RECEIPT_SEND.forbidden
  if (RECEIPT_SEND[code]) return RECEIPT_SEND[code]
  if (receiptSendNothingSent(failure)) return 'No se pudo iniciar el envío. No se envió nada; puedes reintentar.'
  return 'Envío no confirmado. Revisa el historial antes de volver a intentar; no se reenviará automáticamente.'
}

const PACKAGING_START: Record<string, string> = {
  manual_packaging_not_enabled: 'El embalaje manual todavía no está habilitado. No se cambió el pedido.',
  manual_mode_required: 'Este pedido no está en seguimiento manual. No se cambió el pedido.',
  shalom_shipment_exists: 'El pedido ya tiene un envío Shalom registrado. No se cambió el pedido.',
  legacy_packaging_already_started: 'El embalaje de este pedido ya se había iniciado por otra vía.',
  manual_receipt_required: 'Selecciona una boleta de transporte registrada para este pedido.',
  packaging_already_started: 'El embalaje ya se inició con otra boleta. Actualiza la pantalla para ver el estado.',
  invalid_receipt_document_id: 'Selecciona una boleta de transporte válida.',
  not_found: 'No tienes acceso a este pedido o ya no existe.',
  forbidden: 'No tienes permiso para iniciar el embalaje.',
  rate_limited: 'Demasiados intentos seguidos. Espera un minuto y reintenta.',
}

/** A definite rejection (4xx) leaves the order untouched, so the operator may
 * correct the input and retry. Network failures and 5xx stay blocked for review. */
export function packagingStartRejected(failure: ManualCarrierFailure): boolean {
  return failure.status >= 400 && failure.status < 500
}

export function packagingStartMessage(failure: ManualCarrierFailure): string {
  const code = failure.body?.error ?? ''
  if (failure.status === 429) return PACKAGING_START.rate_limited
  if (PACKAGING_START[code]) return PACKAGING_START[code]
  if (failure.status === 403) return PACKAGING_START.forbidden
  return 'No se pudo confirmar el inicio. Revisa el estado del pedido antes de intentarlo otra vez.'
}
