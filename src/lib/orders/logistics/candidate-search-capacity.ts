// Conservative guard for AUD-02: a truncated PostgREST result cannot prove
// a voucher has exactly one candidate. Never auto-associate an incomplete page.
export const MAX_MATCH_CANDIDATES = 50
export function isCandidateSearchComplete(returnedRows: number): boolean {
  return Number.isInteger(returnedRows) &&
    returnedRows >= 0 && returnedRows <= MAX_MATCH_CANDIDATES
}
