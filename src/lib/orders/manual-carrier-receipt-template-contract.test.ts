import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

const source = readFileSync('src/lib/orders/manual-carrier-receipt-send.ts', 'utf8')

describe('Olva / other agencies: ordinary manual receipt, no templates', () => {
  it('uses only the uploaded transport receipt as regular image or PDF media', () => {
    expect(source).toContain("doc.mime_type === 'application/pdf' ? 'document' : 'image'")
    expect(source).toContain('messageType,')
    expect(source).toContain('mediaUrl: signed.signedUrl,')
    expect(source).toContain("origin: 'manual_reply'")
    expect(source).toContain("filename: doc.original_filename")
  })
  it('never chooses a Meta template, packaging message, or automatic tracking flow', () => {
    expect(source).not.toContain("messageType: 'template'")
    expect(source).not.toContain('templateName:')
    expect(source).not.toContain('templateMessageParams:')
    expect(source).not.toContain('WACRM_MANUAL_CARRIER_RECEIPT_TEMPLATE_NAME')
    expect(source).not.toContain('start_manual_carrier_packaging')
    expect(source).not.toContain('send_manual_packaging')
  })
  it('keeps dispatch deduplication, access controls, and withdrawn receipts fail-closed', () => {
    expect(source).toContain("if (withdrawn) return fail(409, 'document_withdrawn')")
    expect(source).toContain('assertConversationOperationalAccess')
    expect(source).toContain("if (prior.status === 'sent')")
    expect(source).toContain("classifySendError(err)")
  })
})
