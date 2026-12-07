import { describe, expect, it } from 'vitest'
import { assessShipmentNoticeDelivery, type NoticeDeliveryEvidence } from './notice-delivery-review'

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
