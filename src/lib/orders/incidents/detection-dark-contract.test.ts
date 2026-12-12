import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'
import { DETECTION_REFUSALS, DETECTION_RULE_CODES } from './detection'

// Static safety contract only; SQL behavior and concurrency still need isolated PostgreSQL QA.
const sql = readFileSync(resolve(process.cwd(), 'supabase/migrations/20261209000000_logistics_incident_detection.sql'), 'utf8').replace(/--.*$/gm, '')
const quoted = (s: string) => [...s.matchAll(/'([^']+)'/g)].map(m => m[1])

describe('F3-01B: inert detector migration (no activation)', () => {
  it('permits only the five implemented rules', () => {
    const a = /CONSTRAINT logistics_incident_rules_implemented CHECK \(type_code IN \(([^)]*)\)/.exec(sql)
    expect(a).not.toBeNull()
    expect(quoted(a![1])).toEqual([...DETECTION_RULE_CODES])
  })
  it('keeps all switches default off and makes no external side effects', () => {
    expect(sql).toMatch(/enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(sql).not.toMatch(/CREATE TRIGGER|cron\.schedule|pg_cron|http_post|net\.http|public\.notifications/i)
    expect(sql).not.toMatch(/INSERT INTO public\.logistics_incident_(rules|settings)/)
  })
  it('never mutates existing orders, payments, messages, or shipments', () => {
    const targets = [...sql.matchAll(/\b(?:ALTER TABLE|INSERT INTO|UPDATE|DELETE FROM|TRUNCATE)\s+public\.([a-z_]+)/g)].map(m => m[1])
    expect(targets.length).toBeGreaterThan(0)
    expect(targets.filter(x => !x.startsWith('logistics_incident'))).toEqual([])
    expect(sql).not.toMatch(/CREATE INDEX[^;]*ON public\.(?:order_|messages|contacts|conversations)/i)
  })
  it('exposes detection only to service_role and refuses disabled setups', () => {
    expect(sql).toMatch(/GRANT EXECUTE ON FUNCTION public\.run_logistics_detection\(UUID, TEXT, INTEGER, TIMESTAMPTZ\) TO service_role/)
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION public\.run_logistics_detection\(UUID, TEXT, INTEGER, TIMESTAMPTZ\) FROM PUBLIC, anon, authenticated/)
    const reasons = [...new Set([...sql.matchAll(/'reason', '([a-z_]+)'/g)].map(m => m[1]))]
    expect(reasons.sort()).toEqual([...DETECTION_REFUSALS].sort())
  })
})
