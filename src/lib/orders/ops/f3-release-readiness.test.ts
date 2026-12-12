import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// This test validates the explicit NO-GO manifest, not release readiness.
const gates = JSON.parse(readFileSync('docs/operations/f3-full-scope-release-gates.json', 'utf8')) as {
  schema_version: number
  rule: string
  gates: Array<{ id: string; component: string; required: boolean; approved: boolean; evidence: string | null }>
}
describe('F3-05 full-scope production gate remains fail-closed', () => {
  it('covers every full-scope blocking decision and release safety gate exactly once', () => {
    expect(gates.schema_version).toBe(1)
    const ids = [
      'scope_acceptance','audit_catalog','notifications','late_cancel','physical_stock',
      'linked_resale','isolated_vps_qa','regressions','backup_restore','release_artifact','explicit_go',
    ]
    expect(gates.gates.map(g => g.id).sort()).toEqual(ids.sort())
    expect(new Set(gates.gates.map(g => g.id)).size).toBe(ids.length)
    expect(gates.rule).toContain('NO-GO')
  })
  it('requires explicit evidence for each gate and defaults unverified gates to NO-GO', () => {
    for (const gate of gates.gates) {
      expect(gate.required, gate.id).toBe(true)
      expect(typeof gate.approved, gate.id).toBe('boolean')
      if (gate.approved) {
        expect(typeof gate.evidence, gate.id).toBe('string')
        expect(gate.evidence?.trim().length, gate.id).toBeGreaterThan(0)
      } else {
        expect(gate.evidence, gate.id).toBeNull()
      }
    }
    expect(gates.gates.some(g => !g.approved)).toBe(true)
  })
})
