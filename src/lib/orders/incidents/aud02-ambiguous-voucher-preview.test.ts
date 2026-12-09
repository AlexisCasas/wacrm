import { describe, expect, it } from 'vitest'
import { decideMatch } from '@/lib/orders/logistics/matching'
import { previewAmbiguousVoucherMatch } from './aud02-ambiguous-voucher-preview'

const one = { id: 'order-one', dni: '12345678', phone: '51900000001' }
const same = { id: 'order-two', dni: '12345678', phone: '51900000001' }
const ocr = { dni: { value: '12345678', confidence: 0.95 },
  phone: { value: '51900000001', confidence: 0.95 } }
describe('F3-01B AUD-02: conservative read-only ambiguous voucher classification', () => {
  it('uses the existing matcher, never selects a customer when two orders match', () => {
    const decision = decideMatch(ocr, [one, same])
    expect(previewAmbiguousVoucherMatch(decision, true)).toEqual({
      eligible: true, code: 'AUD-02', reason: 'ambiguous',
      candidateCount: 2, requiresManualAssociation: true,
    })
  })
  it('rejects repeated hints for the same order instead of inventing an ambiguous incident', () => {
    expect(previewAmbiguousVoucherMatch({
      kind: 'pending', reason: 'ambiguous',
      candidates: [
        {orderId:'order-one',signals:['dni']},
        {orderId:'order-one',signals:['phone']},
      ],
    },true)).toMatchObject({eligible:false,candidateCount:0})
  })
  it('counts only unique verified candidate orders even when matching hints repeat', () => {
    expect(previewAmbiguousVoucherMatch({
      kind: 'pending', reason: 'ambiguous',
      candidates: [
        {orderId:'order-one',signals:['dni']},
        {orderId:'order-two',signals:['phone']},
        {orderId:'order-two',signals:['phone']},
      ],
    },true)).toMatchObject({eligible:true,candidateCount:2})
  })
  it('fails closed when a hint carries no valid strong signal', () => {
    expect(previewAmbiguousVoucherMatch({
      kind:'pending',reason:'ambiguous',
      candidates:[{orderId:'order-one',signals:[]},{orderId:'order-two',signals:['dni']}],
    },true)).toMatchObject({eligible:false,candidateCount:0})
  })
  it('does not classify a voucher already associated with an order', () => {
    expect(previewAmbiguousVoucherMatch(decideMatch(ocr, [one,same]), false).eligible).toBe(false)
  })
  it('does not raise AUD-02 for low confidence, missing signals or a single match', () => {
    const cases = [
      decideMatch(ocr, [one]),
      decideMatch({}, [one,same]),
      decideMatch({dni: {value: '12345678', confidence: 0.1}}, [one,same]),
      decideMatch({dni: {value: '11111111', confidence: 0.95}}, [one,same]),
    ]
    for(const decision of cases) expect(previewAmbiguousVoucherMatch(decision,true)).toEqual({
      eligible: false, code: 'AUD-02', reason: 'not_ambiguous',
      candidateCount: 0, requiresManualAssociation: false,
    })
  })
  it('never exposes candidate identities or OCR personal values in the preview', () => {
    const preview = previewAmbiguousVoucherMatch(decideMatch(ocr, [one,same]),true)
    const json = JSON.stringify(preview)
    for (const secret of ['12345678','51900000001','order-one','order-two'])
      expect(json).not.toContain(secret)
  })
})
