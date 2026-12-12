// F3-02B review-only reconciliation of the shipment message ledger and
// subsequent WhatsApp message status. Never sends, retries or writes anything.
// A ledger "sent" means accepted/recorded; it is NOT proof of delivery.
export type ShipmentNoticeLedgerStatus =
  | 'pending' | 'claimed' | 'sending' | 'sent' | 'failed' | 'uncertain' | 'skipped'
export type ObservedWhatsappStatus = 'sending' | 'sent' | 'delivered' | 'read' | 'failed'
export type NoticeDeliveryReview =
  | 'not_sent'
  | 'awaiting_send'
  | 'requires_manual_resolution'
  | 'requires_retry_review'
  | 'needs_delivery_evidence'
  | 'accepted_not_delivered'
  | 'delivered'
  | 'read'
  | 'delivery_failed_after_acceptance'
  | 'inconsistent_evidence'

export interface NoticeDeliveryEvidence {
  readonly ledgerStatus: ShipmentNoticeLedgerStatus
  readonly whatsappStatus: ObservedWhatsappStatus | null
  readonly linkedMessageId: string | null
}

export function assessShipmentNoticeDelivery(e: NoticeDeliveryEvidence): NoticeDeliveryReview {
  if (e.ledgerStatus === 'skipped') return 'not_sent'
  if (e.ledgerStatus === 'uncertain') return 'requires_manual_resolution'
  if (e.ledgerStatus === 'failed') return 'requires_retry_review'
  if (e.ledgerStatus !== 'sent') return 'awaiting_send'

  // No trusted link to a persisted WhatsApp message: do not infer delivery.
  if (!e.linkedMessageId || !e.whatsappStatus) return 'needs_delivery_evidence'
  switch (e.whatsappStatus) {
    case 'read': return 'read'
    case 'delivered': return 'delivered'
    case 'failed': return 'delivery_failed_after_acceptance'
    case 'sent': return 'accepted_not_delivered'
    default: return 'inconsistent_evidence'
  }
}

/**
 * Read-only join contract for ONE known shipment notice. No recipient fields
 * or status are accepted as proof until the account, conversation and
 * message identifiers have been cross-checked. Consumers must retrieve these
 * rows using account-scoped, authorized queries (this helper grants no access).
 */
export interface NoticeLedgerLink {
  readonly accountId: string
  readonly conversationId: string | null
  readonly messageRowId: string | null
  readonly wamid: string | null
  readonly status: ShipmentNoticeLedgerStatus
}
export interface NoticeMessageLink {
  readonly id: string
  readonly accountId: string
  readonly conversationId: string
  readonly messageId: string | null
  readonly senderType: string
  readonly status: ObservedWhatsappStatus | null
}

/** Fail closed if the status belongs to another message, account, or chat. */
export function reconcileShipmentNotice(
  ledger: NoticeLedgerLink,
  message: NoticeMessageLink | null,
): NoticeDeliveryReview {
  if (ledger.status !== 'sent') {
    return assessShipmentNoticeDelivery({
      ledgerStatus: ledger.status, whatsappStatus: null, linkedMessageId: null,
    })
  }
  if (!ledger.messageRowId || !ledger.conversationId || !ledger.wamid || !message)
    return 'needs_delivery_evidence'
  if (message.id !== ledger.messageRowId ||
      message.accountId !== ledger.accountId ||
      message.conversationId !== ledger.conversationId ||
      message.messageId !== ledger.wamid ||
      message.senderType === 'customer') return 'inconsistent_evidence'
  return assessShipmentNoticeDelivery({
    ledgerStatus: ledger.status,
    linkedMessageId: message.id,
    whatsappStatus: message.status,
  })
}
