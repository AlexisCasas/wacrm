// F3-NR-02 UI allowlist; the database RPC remains authoritative.
// No confirmation of physical receipt, supervisor reopening, financial action
// or new case creation can be initiated from this preview.
export type SafeNonPickupAction = 'mark_offered' | 'refer' | 'start_return' | 'resolve'
export type ManagedNonPickupStatus = 'in_review' | 'offered' | 'referred' | 'in_return' | 'returned' | 'resolved' | null

export function availableNonPickupActions(status: ManagedNonPickupStatus): SafeNonPickupAction[] {
  if (status === 'in_review' || status === 'offered' || status === 'referred') {
    const allowed: SafeNonPickupAction[] = ['mark_offered', 'refer', 'start_return', 'resolve']
    return allowed.filter(action => (action !== 'mark_offered' || status !== 'offered') &&
      (action !== 'refer' || status !== 'referred'))
  }
  return status === 'returned' ? ['resolve'] : []
}
