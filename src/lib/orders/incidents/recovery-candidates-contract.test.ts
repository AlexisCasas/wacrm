import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

// F3-04A · static guards. The BEHAVIOUR is proven against PostgreSQL by supabase/ci/recovery-candidates-test.sql and
// recovery-candidates-concurrency.sh; nothing here replaces them.
// A candidate is a record for internal REVIEW. It is not a resellable product: there is no inventory, no physical check and no approved rule (D03/D04/D05/D13).

const code = readFileSync('supabase/migrations/20261214000000_recovery_candidates.sql', 'utf8').replace(/--.*$/gm, '')

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name)
    return statSync(path).isDirectory() ? files(path) : [path]
  })
}

describe('F3-04A migration: identification only', () => {
  it('is off by default and ships no switch that is on', () => {
    expect(code).toMatch(/identification_enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).not.toMatch(/INSERT INTO public\.recovery_candidate_settings/i)
  })

  it('writes only its own table and never deletes', () => {
    expect([...code.matchAll(/INSERT INTO public\.(\w+)/g)].map((m) => m[1])).toEqual(['recovery_candidates'])
    expect([...new Set([...code.matchAll(/\bUPDATE public\.(\w+)/g)].map((m) => m[1]))]).toEqual(['recovery_candidates'])
    expect(code).not.toMatch(/DELETE FROM/i)
  })

  it('cancels, resolves, stops, reserves, resells, refunds and notifies nothing', () => {
    expect(code).not.toMatch(
      /cancel_order_confirmation\(|resolve_logistics_incident\(|create_logistics_incident\(|stop_order_shipment\(|notifications|order_shipment_messages|whatsapp|cron\.schedule|stock|inventory/i,
    )
  })

  it('defines exactly its own functions and redefines no existing one', () => {
    expect([...code.matchAll(/CREATE OR REPLACE FUNCTION public\.(\w+)/g)].map((m) => m[1])).toEqual([
      'recovery_candidates_guard',
      'recovery_candidate_blockers',
      'recovery_candidates_add',
      'identify_recovery_candidates',
      'dismiss_recovery_candidate',
    ])
  })

  it('is callable by the service only', () => {
    expect(code).not.toMatch(/GRANT EXECUTE[^;]*\b(authenticated|anon|PUBLIC)\b/)
    expect([...code.matchAll(/GRANT EXECUTE ON FUNCTION public\.(\w+)/g)].map((m) => m[1]).sort()).toEqual([
      'dismiss_recovery_candidate',
      'identify_recovery_candidates',
      'recovery_candidate_blockers',
    ])
  })

  it('reuses the F3-02A day criterion instead of its own', () => {
    expect(code).toMatch(/shalom_no_pickup_evaluate\(p_account, 16, p_now\)/)
    expect(code).not.toMatch(/\bINTERVAL\b|\+ *15\b|\+ *20\b/i)
  })

  it('has one reader (the inbox service) and one identifier that only runs when a person asks; nothing in the scheduled scripts', () => {
    const code = (f: string) => readFileSync(f, 'utf8').replace(/\/\*[\s\S]*?\*\//g, '').replace(/^[ \t]*\/\/.*$/gm, '')
    const callers = (dirs: string[], pattern: RegExp) =>
      dirs
        .flatMap((d) => files(d))
        .filter((f) => /\.(ts|tsx|js|cjs|mjs|sh|d)$/.test(f) && !/\.(test|spec)\.(ts|tsx)$/.test(f))
        .filter((f) => pattern.test(code(f)))
        .map((f) => f.replace(/\\/g, '/').replace(/^.*?(src\/|scripts\/)/, '$1'))
    // identification has ONE caller, reached only by a person's POST: no cron or script creates candidates, and nothing calls the internal writer
    expect(callers(['src', 'scripts'], /identify_recovery_candidates/)).toEqual(['src/lib/orders/recovery-candidates/identify.ts'])
    expect(callers(['src', 'scripts'], /identifyCandidatesNow\(/).sort()).toEqual(['src/app/api/orders/recovery-candidates/identify/route.ts', 'src/lib/orders/recovery-candidates/identify.ts'])
    expect(callers(['src', 'scripts'], /recovery_candidates_add/)).toEqual([])
    // the inbox reads the table and calls the dismissal and the read-only blockers function, from ONE service, and the dismissal is locked in code (see its contract test)
    // (identify.ts matches only through the name of the identification function pinned above)
    expect(callers(['src'], /dismiss_recovery_candidate|recovery_candidate_blockers|recovery_candidates/).sort()).toEqual(['src/lib/orders/recovery-candidates/identify.ts', 'src/lib/orders/recovery-candidates/service.ts'])
    expect(callers(['src'], /dismiss_recovery_candidate|recovery_candidate_blockers|from\('recovery_candidates'\)/)).toEqual(['src/lib/orders/recovery-candidates/service.ts'])
    expect(callers(['scripts'], /dismiss_recovery_candidate|recovery_candidate_blockers|recovery_candidates/)).toEqual([])
  })
})
