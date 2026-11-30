import { readFileSync } from 'node:fs'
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
