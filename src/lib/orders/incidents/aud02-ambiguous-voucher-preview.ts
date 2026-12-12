// F3-01B AUD-02 read-only candidate preview. No incident created here.
// Reuses the canonical matcher; never recomputes OCR confidence/association.
// A voucher with several strong-signal matches must be manually associated.
// Only count and fixed code are returned: no DNI, phone or OCR values.
import type { MatchDecision } from '@/lib/orders/logistics/matching'
import { ambiguousMatchEvidence } from '@/lib/orders/incidents/ambiguous-match-evidence'

export type Aud02Preview =
  | { readonly eligible: true; readonly code: 'AUD-02'; readonly reason: 'ambiguous'; readonly candidateCount: number; readonly requiresManualAssociation: true }
  | { readonly eligible: false; readonly code: 'AUD-02'; readonly reason: 'not_ambiguous'; readonly candidateCount: 0; readonly requiresManualAssociation: false }

export function previewAmbiguousVoucherMatch(
  decision: MatchDecision,
  stillPendingAssociation: boolean,
): Aud02Preview {
  // Reuse the canonical, deterministic evidence projector: duplicate hints
  // pointing at ONE order are not multiple candidates, even if array length > 1.
  const evidence = stillPendingAssociation ? ambiguousMatchEvidence(decision) : null
  if (evidence) {
    return {
      eligible: true, code: 'AUD-02', reason: 'ambiguous',
      candidateCount: evidence.candidate_count, requiresManualAssociation: true,
    }
  }
  return {
    eligible: false, code: 'AUD-02', reason: 'not_ambiguous',
    candidateCount: 0, requiresManualAssociation: false,
  }
}
