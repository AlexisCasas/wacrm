import { readFileSync, readdirSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'
import { DETECTION_RULE_CODES, POLICY_DETECTION_REFUSALS, POLICY_RULE_CODES } from './detection'

// Static safety contract only; behaviour, RLS and races run on a disposable PostgreSQL (supabase/ci/logistics-policy-detection-*).
const file = 'supabase/migrations/20270105000000_logistics_policy_detection.sql'
const sql = readFileSync(resolve(process.cwd(), file), 'utf8').replace(/--.*$/gm, '')
const quoted = (s: string) => [...s.matchAll(/'([^']+)'/g)].map((m) => m[1])

describe('F3-01B: rules that wait for a business decision stay off', () => {
  it('covers exactly the six codes and none of the engine ones', () => {
    expect(quoted(/CONSTRAINT logistics_policy_rules_codes CHECK \(type_code IN \(([^)]*)\)/.exec(sql)![1])).toEqual([...POLICY_RULE_CODES])
    expect(quoted(/p_type NOT IN \(([^)]*)\)/.exec(sql)![1])).toEqual([...POLICY_RULE_CODES])
    expect(POLICY_RULE_CODES.filter((c) => (DETECTION_RULE_CODES as readonly string[]).includes(c))).toEqual([])
  })

  it('invents no deadline, field or signal and enables nothing', () => {
    expect(sql).toMatch(/enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    for (const column of ['threshold_hours INTEGER', 'required_from JSONB', 'signals TEXT\\[\\]']) expect(sql).toMatch(new RegExp(`${column},`))
    expect(sql).not.toMatch(/INSERT INTO public\.logistics_(policy_rules|incident_rules|incident_settings)/)
    expect(sql).toMatch(/CONSTRAINT logistics_policy_rules_enabled_needs_approval/)
  })

  it('only reads orders, payments and shipments, and has no side channel', () => {
    const targets = [...sql.matchAll(/\b(?:ALTER TABLE|INSERT INTO|UPDATE|DELETE FROM|TRUNCATE)\s+public\.([a-z_]+)/g)].map((m) => m[1])
    expect(targets.length).toBeGreaterThan(0)
    expect(targets.filter((t) => !/^logistics_(incident|policy)/.test(t))).toEqual([])
    expect(sql).not.toMatch(/CREATE TRIGGER|cron\.schedule|pg_cron|http_post|net\.http|public\.notifications/i)
    expect(sql).not.toMatch(/FUNCTION public\.(run_logistics_detection|logistics_detection_candidates)\b/)
  })

  it('runs only as service_role and nothing in the application calls it', () => {
    expect(sql).toMatch(/GRANT EXECUTE ON FUNCTION public\.run_logistics_policy_detection\(UUID, TEXT, INTEGER, TIMESTAMPTZ\) TO service_role/)
    expect(sql).toMatch(/REVOKE ALL ON FUNCTION public\.run_logistics_policy_detection\(UUID, TEXT, INTEGER, TIMESTAMPTZ\) FROM PUBLIC, anon, authenticated/)
    const reasons = [...new Set([...sql.matchAll(/'reason', '([a-z_]+)'/g)].map((m) => m[1]))]
    expect(reasons.sort()).toEqual([...POLICY_DETECTION_REFUSALS].sort())
    const callers = (['src', 'scripts'] as const).flatMap((dir) =>
      (readdirSync(dir, { recursive: true }) as string[])
        .filter((f) => /\.(ts|tsx|js|mjs|cjs)$/.test(f) && !f.includes('.test.'))
        .filter((f) => /run_logistics_policy_detection|logistics_policy_rules/.test(readFileSync(resolve(dir, f), 'utf8'))),
    )
    expect(callers).toEqual([])
  })
})
