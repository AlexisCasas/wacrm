import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

// F3-03A · static guards. The BEHAVIOUR is proven against PostgreSQL by supabase/ci/late-cancellation-test.sql and
// late-cancellation-concurrency.sh; nothing here replaces them.

const code = readFileSync('supabase/migrations/20261213000000_late_cancellation_requests.sql', 'utf8').replace(/--.*$/gm, '')

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name)
    return statSync(path).isDirectory() ? files(path) : [path]
  })
}

describe('F3-03A migration: a request, never a cancellation', () => {
  it('is off by default', () => {
    expect(code).toMatch(/requests_enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).not.toMatch(/INSERT INTO public\.late_cancellation_settings/i)
  })

  it('writes only its own evidence; the incident goes through the existing function', () => {
    expect([...code.matchAll(/INSERT INTO public\.(\w+)/g)].map((m) => m[1])).toEqual(['late_cancellation_requests'])
    expect(code).not.toMatch(/\bUPDATE public\.|DELETE FROM public\./)
    expect(code).toMatch(/public\.create_logistics_incident\(/)
  })

  it('cancels, resolves, stops and notifies nothing, and redefines no existing function', () => {
    expect(code).not.toMatch(/cancel_order_confirmation\(|resolve_logistics_incident\(|stop_order_shipment\(|notifications|order_shipment_messages|whatsapp|cron\.schedule/i)
    expect([...code.matchAll(/CREATE OR REPLACE FUNCTION public\.(\w+)/g)].map((m) => m[1])).toEqual(['request_late_cancellation'])
    expect(code).not.toMatch(/\bIF\s+CASE\b/)
  })

  it('has no caller in the application or the scheduled scripts', () => {
    const callers = [...files('src'), ...files('scripts')]
      .filter((f) => /\.(ts|tsx|js|cjs|mjs|sh|d)$/.test(f) && !f.endsWith('late-cancellation-contract.test.ts'))
      .filter((f) => /request_late_cancellation/.test(readFileSync(f, 'utf8')))
    expect(callers).toEqual([])
  })
})
