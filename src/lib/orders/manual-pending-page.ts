/** Read-only validation and merge helpers for the independent manual list. */
export interface ManualPendingRow {
  id: string
  customer_name: string
  product_summary: string
  confirmed_at: string
  manual_agency_name: string
  manual_tracking_status: 'pending' | 'packing' | 'processed'
}

export interface ManualPendingPage {
  orders: ManualPendingRow[]
  next_cursor: string | null
}

const statuses = new Set(['pending', 'packing', 'processed'])

/**
 * Stored packaging status -> status of the pending list (same rule as the manual-status endpoint).
 * 'restarted' is "before packaging" again, so it is listed as pending. `null` = a value this list does not know.
 */
export function toManualTrackingStatus(stored: string | null): ManualPendingRow['manual_tracking_status'] | null {
  if (stored === null || stored === 'restarted') return 'pending'
  return statuses.has(stored) ? (stored as ManualPendingRow['manual_tracking_status']) : null
}

export function parseManualPendingPage(value: unknown): ManualPendingPage | null {
  if (typeof value !== 'object' || value === null) return null
  const page = value as Record<string, unknown>
  if (!Array.isArray(page.orders) ||
    !(page.next_cursor === null || (typeof page.next_cursor === 'string' && page.next_cursor.length > 0))) return null
  const rows: ManualPendingRow[] = []
  const unique = new Set<string>()
  for (const raw of page.orders) {
    if (typeof raw !== 'object' || raw === null) return null
    const row = raw as Record<string, unknown>
    if (typeof row.id !== 'string' || !/^[0-9a-f-]{36}$/i.test(row.id) ||
      typeof row.customer_name !== 'string' || typeof row.product_summary !== 'string' ||
      typeof row.confirmed_at !== 'string' || !Number.isFinite(Date.parse(row.confirmed_at)) ||
      typeof row.manual_agency_name !== 'string' || !row.manual_agency_name.trim() ||
      !statuses.has(String(row.manual_tracking_status)) || unique.has(row.id)) return null
    unique.add(row.id)
    rows.push(row as unknown as ManualPendingRow)
  }
  return { orders: rows, next_cursor: page.next_cursor as string | null }
}

export function mergeManualPendingRows(previous: ManualPendingRow[], next: ManualPendingRow[]): ManualPendingRow[] {
  const seen = new Set(previous.map((row) => row.id))
  return previous.concat(next.filter((row) => {
    if (seen.has(row.id)) return false
    seen.add(row.id)
    return true
  }))
}
