// Conservative guard for AUD-02: a truncated PostgREST result cannot prove
// a voucher has exactly one candidate. Never auto-associate an incomplete page.
export const MAX_MATCH_CANDIDATES = 50
export function isCandidateSearchComplete(returnedRows: number): boolean {
  return Number.isInteger(returnedRows) &&
    returnedRows >= 0 && returnedRows <= MAX_MATCH_CANDIDATES
}

/**
 * Both bulk automatic matching and the manual suggestion list must fail
 * closed when order_logistics cannot be read. Treating a failed query as an
 * empty list could silently make already-advanced orders eligible.
 */
export function advancedOrderIds(
  rows: readonly { order_id: string; status: string }[] | null,
  error: { code?: string; message?: string } | null,
): Set<string> {
  if (error || rows === null || !Array.isArray(rows)) {
    throw new Error('logistics_status_lookup_failed')
  }
  const ids = new Set<string>()
  for (const row of rows) {
    if (!row || typeof row.order_id !== 'string' || !row.order_id ||
      typeof row.status !== 'string' || !row.status) {
      throw new Error('invalid_logistics_status_result')
    }
    if (row.status !== 'pending_voucher') ids.add(row.order_id)
  }
  return ids
}
