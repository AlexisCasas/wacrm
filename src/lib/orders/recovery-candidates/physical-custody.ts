// F3-04B preflight only: never evidence of stock or authorization to resell.
// D04, D05, D13, D14 and D15 remain unsigned. This module has NO database,
// payment, shipment or inventory write and NEVER creates a reservation.
import type { CandidateStatus } from './types'

export type CustodyBlocker =
  | 'candidate_not_current'
  | 'missing_unit_identity'
  | 'missing_physical_receipt'
  | 'not_at_verified_custody'
  | 'original_pickup_not_ruled_out'
  | 'missing_return_or_agency_policy'
  | 'missing_approver_policy'
  | 'missing_cost_policy'
  | 'missing_partial_recovery_policy'
  | 'missing_conflict_resolution_policy'

export interface PhysicalCustodyPreflightInput {
  readonly candidate_status: CandidateStatus
  readonly unit_id: string | null
  readonly physical_receipt_id: string | null
  readonly custody_location: 'destination_agency' | 'warehouse' | 'in_return' | 'unknown'
  readonly original_pickup_ruled_out: boolean
  readonly quantity_in_order: number | null
  readonly quantity_physically_verified: number | null
}

export interface PhysicalCustodyPreflight {
  readonly may_reserve: false
  readonly may_resell: false
  readonly physical_custody_confirmed: false
  readonly blockers: readonly CustodyBlocker[]
}

/** A physical receipt ID is only a reference, not proof until independently verified. */
export function assessPhysicalCustody(input: PhysicalCustodyPreflightInput): PhysicalCustodyPreflight {
  const blockers: CustodyBlocker[] = [
    'missing_return_or_agency_policy',
    'missing_approver_policy',
    'missing_cost_policy',
    'missing_conflict_resolution_policy',
  ]
  if (input.candidate_status !== 'identified') blockers.push('candidate_not_current')
  if (typeof input.unit_id !== 'string' || !input.unit_id.trim()) blockers.push('missing_unit_identity')
  if (typeof input.physical_receipt_id !== 'string' || !input.physical_receipt_id.trim()) blockers.push('missing_physical_receipt')
  if (input.custody_location === 'in_return' || input.custody_location === 'unknown')
    blockers.push('not_at_verified_custody')
  if (!input.original_pickup_ruled_out) blockers.push('original_pickup_not_ruled_out')
  if (input.quantity_in_order === null ||
      !Number.isSafeInteger(input.quantity_in_order) || input.quantity_in_order <= 0 ||
      input.quantity_physically_verified === null ||
      !Number.isSafeInteger(input.quantity_physically_verified) ||
      input.quantity_physically_verified <= 0 ||
      input.quantity_physically_verified !== input.quantity_in_order)
    blockers.push('missing_partial_recovery_policy')
  return { may_reserve: false, may_resell: false, physical_custody_confirmed: false, blockers }
}
