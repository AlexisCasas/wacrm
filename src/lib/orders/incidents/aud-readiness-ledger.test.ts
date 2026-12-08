import { existsSync, readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

import { DETECTION_RULE_CODES, POLICY_RULE_CODES } from '@/lib/orders/incidents/detection'
import { INCIDENT_TYPE_CODES } from '@/lib/orders/incidents/types'

// Structural completeness gate only. Every policy-dependent code remains
// explicitly pending until business signoff and executable tests exist.
// Passing here does not certify real-VPS QA or make Fase 3 deployable.
const ledger = JSON.parse(readFileSync('docs/operations/f3-aud-readiness-ledger.json', 'utf8')) as {
  schema_version: number
  catalog: Array<{
    code: string
    state: 'engine' | 'separate' | 'pending'
    evidence?: string
    owner?: string
    blocker?: string
    prepared?: string
  }>
  conditional: { code: string; state: string; blocker: string }
  completion: string
}

describe('F3-01B: no missing AUD cases and no premature completion claim', () => {
  it('accounts exactly once for the full agreed AUD-01..AUD-14 catalog', () => {
    expect(ledger.schema_version).toBe(1)
    expect(ledger.catalog.map(x => x.code)).toEqual([...INCIDENT_TYPE_CODES])
    expect(new Set(ledger.catalog.map(x => x.code)).size).toBe(14)
    expect(ledger.conditional).toMatchObject({ code: 'AUD-15', state: 'not_in_base_catalog' })
    expect(ledger.conditional.blocker.length).toBeGreaterThan(0)
  })

  it('reports only the five actual engine rules and never claims the auxiliary modules are in the engine', () => {
    expect(ledger.catalog.filter(x => x.state === 'engine').map(x => x.code)).toEqual([...DETECTION_RULE_CODES])
    expect(ledger.catalog.filter(x => x.state === 'separate').map(x => [x.code, x.owner])).toEqual([
      ['AUD-02', 'F3-01B-bulk'],
      ['AUD-10', 'F3-02A'],
      ['AUD-12', 'F3-03A'],
    ])
  })

  it('requires an existing code source for implemented rules and an explicit reason for each gap', () => {
    for (const x of ledger.catalog) {
      if (x.state === 'pending') {
        expect(x.blocker?.trim().length ?? 0, x.code).toBeGreaterThan(8)
        expect(x.evidence, x.code).toBeUndefined()
      } else {
        expect(x.evidence, x.code).toBeTruthy()
        expect(existsSync(x.evidence!), x.code).toBe(true)
      }
    }
  })

  it('does not count a prepared rule as done: it stays pending, with its code and its decision', () => {
    const prepared = ledger.catalog.filter(x => x.prepared)
    expect(prepared.map(x => x.code)).toEqual([...POLICY_RULE_CODES])
    for (const x of prepared) {
      expect(x.state, x.code).toBe('pending')
      expect(existsSync(x.prepared!), x.code).toBe(true)
    }
  })

  it('keeps F3 at NO_GO until commercial decisions, isolated QA and unfinished modules are closed', () => {
    expect(ledger.catalog.some(x => x.state === 'pending')).toBe(true)
    expect(ledger.completion).toContain('NO_GO')
    for (const gate of ['VPS QA', 'F3-03B', 'F3-04B', 'F3-04C']) expect(ledger.completion).toContain(gate)
  })
})
