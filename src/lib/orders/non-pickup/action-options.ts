// UI allowlist per state and area; the database RPC remains authoritative. No money, stock or message action exists here.
export type NonPickupUiAction = 'mark_offered' | 'refer' | 'start_return' | 'confirm_return' | 'resolve' | 'reopen'
export type ManagedNonPickupStatus = 'in_review' | 'offered' | 'referred' | 'in_return' | 'returned' | 'resolved' | null

export function availableNonPickupActions(status: ManagedNonPickupStatus, area: 'logistics' | 'supervisor' | 'collections'): NonPickupUiAction[] {
  switch (status) {
    case 'in_review': return ['mark_offered', 'refer', 'start_return', 'resolve']
    case 'offered': return ['refer', 'start_return', 'resolve']
    case 'referred': return ['mark_offered', 'refer', 'start_return', 'resolve']
    case 'in_return': return area === 'supervisor' ? ['resolve'] : area === 'logistics' ? ['confirm_return'] : []
    case 'returned': return ['resolve']
    case 'resolved': return area === 'supervisor' ? ['reopen'] : []
    default: return []
  }
}
