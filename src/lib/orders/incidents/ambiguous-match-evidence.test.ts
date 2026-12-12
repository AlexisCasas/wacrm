import { describe, expect, it } from 'vitest'
import { ambiguousMatchEvidence } from './ambiguous-match-evidence'
import { decideMatch, type MatchDecision, type MatchCandidateOrder } from '@/lib/orders/logistics/matching'

const fields = {
  dni: { value: '12345678', confidence: 0.95 },
  phone: { value: '51900000001', confidence: 0.95 },
}
const orders: MatchCandidateOrder[] = [
  { id: 'order-a', dni: '12345678', phone: '51900000001' },
  { id: 'order-b', dni: '12345678', phone: '51900000001' },
]

describe('AUD-02: minimal evidence from the existing conservative matcher', () => {
  it('records both candidate order IDs and signals, without leaking OCR values', () => {
    const match = decideMatch(fields, orders)
    expect(ambiguousMatchEvidence(match)).toEqual({
      reason: 'ambiguous',
      candidate_count: 2,
      candidates: [
        { order_id: 'order-a', matched_signals: ['dni', 'phone'] },
        { order_id: 'order-b', matched_signals: ['dni', 'phone'] },
      ],
    })
    const text = JSON.stringify(ambiguousMatchEvidence(match))
    expect(text).not.toContain(fields.dni.value)
    expect(text).not.toContain(fields.phone.value)
    expect(text).not.toContain('confidence')
  })

  it('returns null for a unique automatic association or other pending reasons', () => {
    expect(ambiguousMatchEvidence(decideMatch(fields, orders.slice(0, 1)))).toBeNull()
    expect(ambiguousMatchEvidence(decideMatch({}, orders))).toBeNull()
    expect(ambiguousMatchEvidence(decideMatch(fields, []))).toBeNull()
  })

  it('is deterministic and collapses duplicate hints without inflating ambiguity', () => {
    const match: MatchDecision = {
      kind: 'pending',
      reason: 'ambiguous',
      candidates: [
        { orderId: 'order-b', signals: ['phone'] },
        { orderId: 'order-a', signals: ['dni', 'phone'] },
        { orderId: 'order-b', signals: ['phone'] },
      ],
    }
    expect(ambiguousMatchEvidence(match)).toEqual({
      reason: 'ambiguous',
      candidate_count: 2,
      candidates: [
        { order_id: 'order-a', matched_signals: ['dni', 'phone'] },
        { order_id: 'order-b', matched_signals: ['phone'] },
      ],
    })
  })

  it('rejects malformed or single-order hints rather than recording false incidents', () => {
    expect(ambiguousMatchEvidence({
      kind: 'pending', reason: 'ambiguous', candidates: [
        { orderId: 'same', signals: ['dni'] }, { orderId: 'same', signals: ['phone'] },
      ],
    })).toBeNull()
    expect(ambiguousMatchEvidence({
      kind: 'pending', reason: 'ambiguous', candidates: [
        { orderId: '', signals: ['dni'] }, { orderId: 'other', signals: ['phone'] },
      ],
    })).toBeNull()
    expect(ambiguousMatchEvidence({
      kind: 'pending', reason: 'ambiguous', candidates: [
        { orderId: 'a', signals: [] }, { orderId: 'b', signals: ['phone'] },
      ],
    })).toBeNull()
  })
})
