import type { MatchDecision, StrongSignal } from '@/lib/orders/logistics/matching'

// AUD-02 evidence projector. Pure function only: it never selects an order,
// creates an incident, stores OCR data, nor changes a voucher association.
// Persist only inside the authorized F3 incident flow after source validation.
export interface AmbiguousMatchEvidence {
  readonly reason: 'ambiguous'
  readonly candidate_count: number
  readonly candidates: readonly {
    readonly order_id: string
    readonly matched_signals: readonly StrongSignal[]
  }[]
}

const STRONG = ['dni', 'phone'] as const satisfies readonly StrongSignal[]

/** Produce a minimal, deterministic hint for an AUD-02 incident. */
export function ambiguousMatchEvidence(decision: MatchDecision): AmbiguousMatchEvidence | null {
  if (decision.kind !== 'pending' || decision.reason !== 'ambiguous') return null

  const byOrder = new Map<string, Set<StrongSignal>>()
  for (const candidate of decision.candidates) {
    if (typeof candidate.orderId !== 'string' || !candidate.orderId.trim()) return null
    if (!Array.isArray(candidate.signals)) return null
    const signals = candidate.signals.filter((signal): signal is StrongSignal => STRONG.includes(signal))
    if (signals.length === 0 || signals.length !== candidate.signals.length) return null
    const existing = byOrder.get(candidate.orderId) ?? new Set<StrongSignal>()
    for (const signal of signals) existing.add(signal)
    byOrder.set(candidate.orderId, existing)
  }
  // Two distinct pending orders are required. Repeated hints for the same
  // order must not manufacture an "ambiguous" incident.
  if (byOrder.size < 2) return null

  const candidates = [...byOrder]
    .sort(([a], [b]) => a.localeCompare(b, 'en'))
    .map(([order_id, set]) => ({
      order_id,
      matched_signals: STRONG.filter(signal => set.has(signal)),
    }))

  return { reason: 'ambiguous', candidate_count: candidates.length, candidates }
}
