import { describe, expect, it } from 'vitest'
import { isCandidateSearchComplete, MAX_MATCH_CANDIDATES } from './candidate-search-capacity'

describe('AUD-02: incomplete candidate pages must never permit automatic association', () => {
  it('allows only known complete pages inside the configured upper bound', () => {
    expect(MAX_MATCH_CANDIDATES).toBe(50)
    for (const n of [0, 1, 2, 49, 50]) expect(isCandidateSearchComplete(n)).toBe(true)
  })
  it('fails closed on an extra record or malformed row count', () => {
    for (const n of [51, 52, 100, -1, 1.5, Number.NaN, Infinity]) {
      expect(isCandidateSearchComplete(n)).toBe(false)
    }
  })
})
