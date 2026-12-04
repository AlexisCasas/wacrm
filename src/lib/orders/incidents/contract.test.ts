import { existsSync, readFileSync } from 'node:fs'
import { resolve } from 'node:path'

import { describe, expect, it } from 'vitest'

import {
  INCIDENT_AREAS,
  INCIDENT_EVENT_TYPES,
  INCIDENT_EVIDENCE_KINDS,
  INCIDENT_PRIORITIES,
  INCIDENT_REFUSALS,
  INCIDENT_STATUSES,
  INCIDENT_SUBJECT_KINDS,
  INCIDENT_TYPE_CODES,
} from './types'

// STATIC contract only: it reads the SQL as text. Behaviour (permissions, isolation, idempotency, concurrency, history) is proven against a real
// PostgreSQL by supabase/ci/logistics-incidents-test.sql and logistics-incidents-concurrency.sh; this file is not a substitute for them.

const sql = readFileSync(resolve(process.cwd(), 'supabase/migrations/20261208000000_logistics_incidents.sql'), 'utf8')
const code = sql.replace(/--.*$/gm, '')

const list = (pattern: RegExp): string[] => {
  const match = pattern.exec(code)
  expect(match, String(pattern)).not.toBeNull()
  return [...match![1].matchAll(/'([^']+)'/g)].map((m) => m[1])
}

describe('logistics incidents: TypeScript and SQL agree', () => {
  it('seeds exactly AUD-01..AUD-14 (AUD-15 needs an external source and is not part of F3-01A)', () => {
    expect([...code.matchAll(/\('(AUD-\d{2})',/g)].map((m) => m[1])).toEqual([...INCIDENT_TYPE_CODES])
  })

  it('has the same closed lists', () => {
    expect(list(/CONSTRAINT logistics_incidents_status CHECK \(status IN \(([^)]*)\)/)).toEqual([...INCIDENT_STATUSES])
    expect(list(/CONSTRAINT logistics_incidents_priority CHECK \(priority IN \(([^)]*)\)/)).toEqual([...INCIDENT_PRIORITIES])
    expect(list(/CONSTRAINT logistics_incidents_area CHECK \(area IN \(([^)]*)\)/)).toEqual([...INCIDENT_AREAS])
    expect(list(/subject_kinds <@ ARRAY\[([^\]]*)\]/)).toEqual([...INCIDENT_SUBJECT_KINDS])
    expect(list(/CONSTRAINT logistics_incident_events_type CHECK \(event_type IN \(([^)]*)\)/)).toEqual([...INCIDENT_EVENT_TYPES])
    expect(list(/CONSTRAINT logistics_incident_evidence_kind CHECK \(kind IN \(([^)]*)\)/)).toEqual([...INCIDENT_EVIDENCE_KINDS])
    const reasons = [...new Set([...code.matchAll(/'reason', '([a-z_]+)'/g)].map((m) => m[1]))]
    expect(reasons.sort()).toEqual([...INCIDENT_REFUSALS].sort())
  })
})

describe('logistics incidents: purely additive and off by default', () => {
  it('alters and writes only its own objects', () => {
    const targets = [...code.matchAll(/\b(?:ALTER TABLE|INSERT INTO|UPDATE|DELETE FROM|DROP TABLE|TRUNCATE)\s+public\.([a-z_]+)/g)].map((m) => m[1])
    expect(targets.length).toBeGreaterThan(0)
    expect(targets.filter((t) => !t.startsWith('logistics_incident'))).toEqual([])
    const triggerTables = [...code.matchAll(/CREATE TRIGGER \S+\s+BEFORE [A-Z ]+ ON public\.([a-z_]+)/g)].map((m) => m[1])
    expect(triggerTables.filter((t) => !t.startsWith('logistics_incident'))).toEqual([])
    const functions = [...code.matchAll(/CREATE OR REPLACE FUNCTION public\.([a-z_]+)/g)].map((m) => m[1])
    expect(functions.filter((f) => !f.includes('logistics_incident'))).toEqual([])
  })

  it('enables no account', () => {
    expect(code).not.toMatch(/INSERT INTO public\.logistics_incident_settings/)
    expect(code).toMatch(/enabled BOOLEAN NOT NULL DEFAULT FALSE/)
  })
})

// PL/pgSQL ends the condition of IF / ELSIF at the first THEN that is outside parentheses and strings. A bare CASE there is cut at its own THEN and
// the migration does not apply ("syntax error at end of input"), so a CASE inside a condition must always be wrapped in parentheses.
function conditionsWithBareCase(source: string): string[] {
  const found: string[] = []
  for (const start of source.matchAll(/^[ \t]*(?:IF|ELSIF|ELSEIF)\b/gm)) {
    const token = /'(?:[^']|'')*'|[()]|\b(?:CASE|THEN)\b/gi
    token.lastIndex = start.index + start[0].length
    let depth = 0
    for (let m = token.exec(source); m; m = token.exec(source)) {
      const word = m[0].toUpperCase()
      if (word === '(') depth++
      else if (word === ')') depth--
      else if (depth === 0 && word === 'THEN') break
      else if (depth === 0 && word === 'CASE') {
        found.push(source.slice(start.index, source.indexOf('\n', start.index)).trim())
        break
      }
    }
  }
  return found
}

describe('logistics incidents: no PL/pgSQL condition with a bare CASE', () => {
  it('detects the form that broke the migration and accepts the parenthesised one', () => {
    expect(conditionsWithBareCase("  IF CASE WHEN a THEN b ELSE TRUE END THEN\n")).toHaveLength(1)
    expect(conditionsWithBareCase("  ELSIF x AND CASE WHEN a THEN b END THEN\n")).toHaveLength(1)
    expect(conditionsWithBareCase("  IF (CASE WHEN a THEN b ELSE TRUE END) THEN\n")).toEqual([])
    expect(conditionsWithBareCase("  IF a = 'CASE' THEN\n    v := CASE WHEN a THEN b END;\n")).toEqual([])
  })

  it('has none in the migrations', () => {
    expect(conditionsWithBareCase(code)).toEqual([])
    // F3-01C's minimal QA candidate ships F3-01A only. Full F3 candidates
    // also ship detection migrations; enforce the same rule wherever present.
    for (const file of ['20261209000000_logistics_incident_detection.sql', '20261210000000_logistics_detection_hardening.sql']) {
      const path = resolve(process.cwd(), 'supabase/migrations', file)
      if (!existsSync(path)) continue
      const detection = readFileSync(path, 'utf8')
      expect(conditionsWithBareCase(detection.replace(/--.*$/gm, '')), file).toEqual([])
    }
  })
})
