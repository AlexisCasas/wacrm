import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

const source = readFileSync('src/lib/orders/manual-carrier-receipt-send.ts', 'utf8')

describe('manual agency receipt template safety contract', () => {
  it('rejects unconfigured or non-approved templates before claiming a dispatch', () => {
    const preflight = source.slice(0, source.indexOf("const { data: claimRaw"))
    expect(preflight).toContain('transport_template_not_configured')
    expect(preflight).toContain('transport_template_not_approved')
    expect(preflight).toContain('transport_template_incompatible')
    expect(preflight).toContain('manualCarrierTemplateHasShalomContent')
    expect(preflight).toContain("extractVariableIndices(template.body_text).length !== 0")
  })
  it('sends the approved transport template with the receipt as a media header, never ordinary media', () => {
    expect(source).toContain("messageType: 'template'")
    expect(source).toContain('headerMediaUrl: signed.signedUrl')
    expect(source).not.toContain('mediaUrl: signed.signedUrl,')
    expect(source).toContain("origin: 'manual_reply'")
  })
})
