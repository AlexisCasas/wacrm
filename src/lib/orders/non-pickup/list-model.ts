import { projectFromShalomEvaluation, type ExistingShalomRow } from './shalom-source'
import type { NonPickupBucket } from './eligibility'

// F3-NR-04 read model for the shared Logistics view. No database calls, no PII,
// no side effects. The caller is responsible for account/RLS authorization,
// a bounded paginated query and the current guide's verified Shalom evaluation.
export type NonPickupManagementStatus =
  | 'in_review' | 'offered' | 'referred' | 'in_return' | 'returned' | 'resolved'

export type NonPickupListFilter = 'active' | 'review_offer' | 'abandonment_review' | 'resolved' | 'requires_review'

export interface NonPickupListSource extends ExistingShalomRow {
  readonly management_status: NonPickupManagementStatus | null
  readonly management_updated_at: string | null
}

export interface NonPickupListItem {
  readonly order_id: string
  readonly arrival_date: string | null
  readonly days_since_arrival: number | null
  readonly age_bucket: NonPickupBucket
  readonly management_status: NonPickupManagementStatus | null
  readonly management_updated_at: string | null
  readonly active: boolean
}

const MANAGEMENT: readonly NonPickupManagementStatus[] = [
  'in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved',
]

export function isNonPickupManagementStatus(status: unknown): status is NonPickupManagementStatus {
  return typeof status === 'string' && MANAGEMENT.some(s => s === status)
}

export function toNonPickupListItem(row: NonPickupListSource, now: Date): NonPickupListItem {
  const status = isNonPickupManagementStatus(row.management_status) ? row.management_status : null
  const projection = projectFromShalomEvaluation(row, now, status)
  return {
    order_id: row.order_id,
    arrival_date: row.arrival_date,
    days_since_arrival: projection.daysSinceArrival,
    age_bucket: projection.bucket,
    management_status: status,
    management_updated_at: row.management_updated_at,
    active: projection.active,
  }
}

/** Filters one already-bounded page, never pulls more rows from another account. */
export function filterNonPickupList(items: readonly NonPickupListItem[], filter: NonPickupListFilter): NonPickupListItem[] {
  switch (filter) {
    case 'active': return items.filter(item => item.active)
    case 'review_offer': return items.filter(item => item.active && item.age_bucket === 'review_offer')
    case 'abandonment_review': return items.filter(item => item.active && item.age_bucket === 'abandonment_review')
    case 'resolved': return items.filter(item => item.management_status === 'resolved')
    case 'requires_review': return items.filter(item => item.age_bucket === 'requires_review')
  }
}
