import { readFileSync, readdirSync } from 'node:fs'
import { join, resolve } from 'node:path'

import { describe, expect, it } from 'vitest'

import { DETECTION_REFUSALS, DETECTION_RULE_CODES } from './detection'

// STATIC contract only. Behaviour is proven against a real PostgreSQL by supabase/ci/logistics-detection-test.sql and
// logistics-detection-concurrency.sh.

const root = process.cwd()
const code = readFileSync(resolve(root, 'supabase/migrations/20261209000000_logistics_incident_detection.sql'), 'utf8').replace(/--.*$/gm, '')

const hardening = readFileSync(resolve(root, 'supabase/migrations/20261210000000_logistics_detection_hardening.sql'), 'utf8').replace(/--.*$/gm, '')

const quoted = (text: string) => [...text.matchAll(/'([^']+)'/g)].map((m) => m[1])

function sources(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const path = join(dir, entry.name)
    if (entry.isDirectory()) return sources(path)
    return /\.tsx?$/.test(entry.name) && !/\.test\.tsx?$/.test(entry.name) ? [path] : []
  })
}

describe('logistics detection: TypeScript and SQL agree', () => {
  it('enables and runs exactly the implemented rules', () => {
    const constraint = /CONSTRAINT logistics_incident_rules_implemented CHECK \(type_code IN \(([^)]*)\)/.exec(code)
    expect(quoted(constraint![1])).toEqual([...DETECTION_RULE_CODES])
    const guard = /p_type NOT IN \(([^)]*)\)/.exec(code)
    expect(quoted(guard![1])).toEqual([...DETECTION_RULE_CODES])
  })

  it('refuses for the declared reasons', () => {
    const reasons = [...new Set([...code.matchAll(/'reason', '([a-z_]+)'/g)].map((m) => m[1]))]
    expect(reasons.sort()).toEqual([...DETECTION_REFUSALS].sort())
  })
})

describe('logistics detection: reads sources, writes only incidents, runs only when asked', () => {
  it('writes and alters only logistics_incident* tables', () => {
    const targets = [...code.matchAll(/\b(?:ALTER TABLE|INSERT INTO|UPDATE|DELETE FROM|DROP TABLE|TRUNCATE)\s+public\.([a-z_]+)/g)].map((m) => m[1])
    expect(targets.length).toBeGreaterThan(0)
    expect(targets.filter((t) => !t.startsWith('logistics_incident'))).toEqual([])
  })

  it('creates no trigger, schedule, notification or enabled row', () => {
    expect(code).not.toMatch(/CREATE TRIGGER|cron\.schedule|pg_cron|public\.notifications/i)
    expect(code).not.toMatch(/INSERT INTO public\.logistics_incident_(rules|settings)/)
  })

  it('hardening only adds indexes to source tables and keeps the same rules and refusals', () => {
    const writes = [...hardening.matchAll(/\b(?:ALTER TABLE|INSERT INTO|UPDATE|DELETE FROM|DROP \w+|TRUNCATE)\s+public\.([a-z_]+)/g)].map((m) => m[1])
    expect(writes.filter((t) => !t.startsWith('logistics_incident'))).toEqual([])
    expect(hardening).not.toMatch(/CREATE TRIGGER|cron\.schedule|pg_cron|public\.notifications|logistics_incident_(rules|settings) \(account_id/i)
    expect(quoted(/p_type NOT IN \(([^)]*)\)/.exec(hardening)![1])).toEqual([...DETECTION_RULE_CODES])
    const reasons = [...new Set([...hardening.matchAll(/'reason', '([a-z_]+)'/g)].map((m) => m[1]))]
    expect(reasons.sort()).toEqual([...DETECTION_REFUSALS].sort())
  })

  it('is not called by the application', () => {
    const callers = sources(resolve(root, 'src')).filter((file) => readFileSync(file, 'utf8').includes('run_logistics_detection'))
    expect(callers).toEqual([])
  })
})

describe('F3-01B.1 concurrent indexes migration', () => {
  const indexes = readFileSync(resolve(process.cwd(), 'supabase/migrations/20261210000001_logistics_detection_indexes.sql'), 'utf8').replace(/--.*$/gm, '')

  it('only creates the five partial indexes CONCURRENTLY, with no transaction control', () => {
    const statements = indexes.split(';').map((s) => s.trim()).filter(Boolean)
    expect(statements).toHaveLength(5)
    for (const s of statements) expect(s).toMatch(/^CREATE INDEX CONCURRENTLY IF NOT EXISTS \w+_detect_\w*idx ON public\.\w+ \(account_id\)\s+WHERE /)
    expect(indexes).not.toMatch(/\b(BEGIN|COMMIT|ROLLBACK|START TRANSACTION)\b/i)
  })

  it('the function migration no longer builds indexes', () => {
    expect(hardening).not.toMatch(/CREATE INDEX/i)
  })
})
