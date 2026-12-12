import { existsSync, readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// F3 QA traceability only: a file path is an evidence entrypoint, NOT a
// verified assertion or proof of a passing CI run, isolated VPS, or production.
const source = readFileSync('docs/operations/F3-QA-ACCEPTANCE-CONTRACT-NO-BIZ-20261205.md', 'utf8')
const map = JSON.parse(readFileSync('docs/operations/f3-qa-evidence-map.json', 'utf8')) as {
  schema_version: number
  policy: string
  cases: Array<{
    id: string
    evidence_paths: string[]
    coverage_review: string
    ci_execution: string
    vps_qa: string
  }>
}

describe('F3 planning QA: evidence map never masquerades as an approved release', () => {
  it('tracks each SAFE-01 through SAFE-20 case exactly once, without inventing additional approvals', () => {
    const ids = Array.from({ length: 20 }, (_, i) => `SAFE-${String(i + 1).padStart(2, '0')}`)
    expect(map.schema_version).toBe(1)
    expect(map.cases.map((c) => c.id).sort()).toEqual(ids)
    expect(new Set(map.cases.map((c) => c.id)).size).toBe(ids.length)
    expect([...source.matchAll(/\| (SAFE-\d{2}) \|/g)].map((m) => m[1]).sort()).toEqual(ids)
  })

  it('every evidence entrypoint exists and stays inside the checked-out repository', () => {
    for (const c of map.cases) {
      expect(c.evidence_paths.length, `${c.id} must have evidence entrypoints`).toBeGreaterThan(0)
      expect(new Set(c.evidence_paths).size, `${c.id}: no duplicate paths`).toBe(c.evidence_paths.length)
      for (const path of c.evidence_paths) {
        expect(path, `${c.id}: invalid evidence path`).toMatch(/^(supabase\/ci\/|scripts\/qa\/|src\/|\.github\/workflows\/)[a-zA-Z0-9_./()[\]-]+$/)
        expect(path.split('/')).not.toContain('..')
        expect(existsSync(path), `${c.id}: missing ${path}`).toBe(true)
      }
    }
  })

  it('evidence file existence cannot be recorded as executed, approved or VPS-certified', () => {
    expect(map.policy).toContain('NOT proof')
    for (const c of map.cases) {
      expect(c.coverage_review).toBe('not_verified')
      expect(c.ci_execution).toBe('not_verified_for_this_head')
      expect(c.vps_qa).toBe('not_certified')
    }
  })
})
