import { describe, expect, it } from 'vitest'
import { assessShipmentNoticeDelivery, reconcileShipmentNotice, type NoticeDeliveryEvidence } from './notice-delivery-review'

const review = (ledgerStatus: NoticeDeliveryEvidence['ledgerStatus'],
  whatsappStatus: NoticeDeliveryEvidence['whatsappStatus'] = null,
  linkedMessageId: string | null = null,
) => assessShipmentNoticeDelivery({ ledgerStatus, whatsappStatus, linkedMessageId })

describe('F3-02B: WhatsApp notice evidence is not inferred from send acceptance', () => {
  it('never calls a send accepted by Meta a delivery without actual delivery/read evidence', () => {
    expect(review('sent')).toBe('needs_delivery_evidence')
    expect(review('sent', 'sent', 'synthetic-id')).toBe('accepted_not_delivered')
    expect(review('sent', 'delivered', null)).toBe('needs_delivery_evidence')
    expect(review('sent', 'sending', 'synthetic-id')).toBe('inconsistent_evidence')
  })
  it('detects later failed WhatsApp delivery despite an earlier successful ledger send', () => {
    expect(review('sent', 'failed', 'synthetic-id')).toBe('delivery_failed_after_acceptance')
    expect(review('sent', 'delivered', 'synthetic-id')).toBe('delivered')
    expect(review('sent', 'read', 'synthetic-id')).toBe('read')
  })
  it('preserves separate handling of uncertain, failed, skipped and pending dispatches', () => {
    expect(review('uncertain', 'sent', 'synthetic-id')).toBe('requires_manual_resolution')
    expect(review('failed')).toBe('requires_retry_review')
    expect(review('skipped')).toBe('not_sent')
    for (const state of ['pending', 'claimed', 'sending'] as const) {
      expect(review(state)).toBe('awaiting_send')
    }
  })
})

describe('F3-02B: delivery status must match the exact outbound message and tenant', () => {
  const ledger = {
    accountId: 'tenant-A', conversationId: 'chat-A', messageRowId: 'row-A',
    wamid: 'wamid-A', status: 'sent' as const,
  }
  const message = {
    id: 'row-A', accountId: 'tenant-A', conversationId: 'chat-A',
    messageId: 'wamid-A', senderType: 'agent', status: 'delivered' as const,
  }
  it('accepts real linked delivery evidence only after all identities match', () => {
    expect(reconcileShipmentNotice(ledger, message)).toBe('delivered')
    expect(reconcileShipmentNotice(ledger, {...message,status: 'read'})).toBe('read')
    expect(reconcileShipmentNotice(ledger, {...message,status: 'failed'})).toBe('delivery_failed_after_acceptance')
  })
  it('rejects a status belonging to another account, chat, message, wamid or inbound client', () => {
    for (const mismatched of [
      {...message,accountId:'tenant-B'}, {...message,conversationId:'chat-B'},
      {...message,id:'row-B'}, {...message,messageId:'wamid-B'},
      {...message,senderType:'customer'},
    ]) expect(reconcileShipmentNotice(ledger,mismatched)).toBe('inconsistent_evidence')
  })
  it('handles absent or incomplete identity as missing delivery evidence', () => {
    expect(reconcileShipmentNotice(ledger,null)).toBe('needs_delivery_evidence')
    expect(reconcileShipmentNotice({...ledger,wamid:null},message)).toBe('needs_delivery_evidence')
    expect(reconcileShipmentNotice({...ledger,messageRowId:null},message)).toBe('needs_delivery_evidence')
    expect(reconcileShipmentNotice({...ledger,conversationId:null},message)).toBe('needs_delivery_evidence')
    expect(reconcileShipmentNotice(ledger,{...message,status:null})).toBe('needs_delivery_evidence')
  })
  it('never transforms a failed or uncertain ledger into delivered on a later webhook alone', () => {
    expect(reconcileShipmentNotice({...ledger,status:'uncertain'},message)).toBe('requires_manual_resolution')
    expect(reconcileShipmentNotice({...ledger,status:'failed'},message)).toBe('requires_retry_review')
    expect(reconcileShipmentNotice({...ledger,status:'skipped'},message)).toBe('not_sent')
  })
})
