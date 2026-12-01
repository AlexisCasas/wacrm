import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

import { extractDestinationDate, summarizeRaw } from './normalize'

// F3-02A · static and pure guards. The BEHAVIOUR of the detector (dates, exclusions, idempotency, isolation) is proven against PostgreSQL by
// supabase/ci/shalom-no-pickup-test.sql and shalom-no-pickup-concurrency.sh; nothing here replaces them.

const MIGRATION = 'supabase/migrations/20261211000000_shalom_no_pickup_detection.sql'
const sql = readFileSync(MIGRATION, 'utf8')
const code = sql.replace(/--.*$/gm, '')

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name)
    return statSync(path).isDirectory() ? files(path) : [path]
  })
}

describe('F3-02A migration: off by default, additive, silent', () => {
  it('both switches are off and the day criterion has no default', () => {
    expect(code).toMatch(/enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).toMatch(/open_incidents BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).toMatch(/due_offset_days SMALLINT,/)
    expect(code).not.toMatch(/due_offset_days SMALLINT[^,]*DEFAULT/)
    expect(code).not.toMatch(/INSERT INTO public\.shalom_no_pickup_settings/i)
  })

  it('writes only its own tables and the incident tables', () => {
    const written = [...code.matchAll(/(?:INSERT INTO|(?<!BEFORE |AFTER INSERT OR )UPDATE|DELETE FROM)\s+public\.(\w+)/g)].map((m) => m[1])
    expect([...new Set(written)].sort()).toEqual([
      'logistics_incident_events', 'logistics_incidents', 'order_shipment_arrivals', 'shalom_no_pickup_detections',
    ])
  })

  it('creates no notification or message and alters no existing table', () => {
    expect(code).not.toMatch(/INSERT INTO public\.(notifications|messages|order_shipment_messages|order_shipment_alerts)/i)
    expect(code).not.toMatch(/order_shipments_notify_alert|claim_shipment_messages|pg_net|http_post/i)
    const altered = [...code.matchAll(/ALTER TABLE (?:public\.)?(\w+)/g)].map((m) => m[1])
    expect(new Set(altered)).toEqual(new Set(['shalom_no_pickup_settings', 'order_shipment_arrivals', 'shalom_no_pickup_detections']))
  })

  it('PL/pgSQL conditions that start with CASE are parenthesised', () => {
    expect(code).not.toMatch(/\bIF\s+CASE\b/)
  })

  it('nothing in the application or the scheduled scripts runs the detector', () => {
    const callers = [...files('src'), ...files('scripts')]
      .filter((f) => /\.(ts|tsx|js|cjs|mjs|sh|d)$/.test(f) && !f.endsWith('no-pickup-contract.test.ts'))
      .filter((f) => /shalom_no_pickup/.test(readFileSync(f, 'utf8')))
    expect(callers).toEqual([])
  })
})

describe('what the database rules rely on from the Shalom adapter', () => {
  it('a dated `entregado` object reaches last_raw as "[obj]" (delivery not confirmed, never claimed as not picked up)', () => {
    const summary = summarizeRaw({ status: { entregado: { fecha: '2026-07-18' }, destino: { completo: true } }, order: {} })
    expect(summary.entregado).toBe('[obj]')
    expect(summarizeRaw({ status: { entregado: false }, order: {} }).entregado).toBe(false)
  })

  it('a date without time is parsed as midnight UTC, which in Lima is the previous day', () => {
    const parsed = extractDestinationDate({ status: { destino: { completo: true, fecha: '2026-07-02' } }, order: {} })
    expect(parsed).toBe('2026-07-02T00:00:00.000Z')
    expect(new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Lima' }).format(new Date(parsed!))).toBe('2026-07-01')
  })
})
