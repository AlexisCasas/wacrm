import { projectNonPickup, type ArrivalBasis, type NonPickupProjection } from './eligibility'

// Data contract for the EXISTING service-role-only read evaluator,
// shalom_no_pickup_evaluate (F3-02A). This does not call the RPC.
// A future HTTP read service must authorize Logistics / Supervisor for the
// session's account FIRST and never return another account's rows.
export type ExistingShalomOutcome =
  | 'eligible' | 'not_due' | 'picked_up' | 'cancelled' | 'closed'
  | 'not_at_destination' | 'guide_change_ambiguous'
  | 'no_reliable_date' | 'delivery_ambiguous'
  | 'tracking_attention' | 'awaiting_confirmation'

export interface ExistingShalomRow {
  readonly order_id: string
  readonly arrival_date: string | null
  readonly date_basis: ArrivalBasis
  readonly outcome: ExistingShalomOutcome
}

// The existing evaluator takes an offset fixed at 16. It is a trustworthy
// *eligibility signal*, not the source of D+20/30 labels. D+20 and D+30
// are calculated separately from its Lima arrival_date once it confirms
// the current guide's status. No new scheduler, messages, or payment effects.
export function projectFromShalomEvaluation(
  row: ExistingShalomRow,
  now: Date,
  managementStatus: 'in_review' | 'offered' | 'referred' | 'in_return' | 'returned' | 'resolved' | null = null,
): NonPickupProjection {
  if (row.outcome === 'picked_up' || row.outcome === 'cancelled' || row.outcome === 'closed' || row.outcome === 'not_at_destination') {
    return { bucket: 'not_applicable', daysSinceArrival: null, active: false }
  }

  // Do not interpret a stale last-success, ambiguous delivered flag, changed
  // guide, unknown date, or unreliable provider state as an abandoned order.
  if (row.outcome !== 'eligible' && row.outcome !== 'not_due') {
    return { bucket: 'requires_review', daysSinceArrival: null, active: false }
  }

  return projectNonPickup({
    arrivalDayLima: row.arrival_date,
    dateBasis: row.date_basis,
    now,
    atDestination: true,
    pickedUp: false,
    cancelled: false,
    finalized: false,
    guideAmbiguous: false,
    managementStatus,
  })
}
