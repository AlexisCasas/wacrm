import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

import { minimizeSuccessBody } from './http-provider'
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
      'logistics_incident_events', 'logistics_incidents', 'order_shipment_arrival_capture_failures', 'order_shipment_arrivals', 'shalom_no_pickup_detections',
    ])
  })

  it('creates no notification or message and alters no existing table', () => {
    expect(code).not.toMatch(/INSERT INTO public\.(notifications|messages|order_shipment_messages|order_shipment_alerts)/i)
    expect(code).not.toMatch(/order_shipments_notify_alert|claim_shipment_messages|pg_net|http_post/i)
    const altered = [...code.matchAll(/ALTER TABLE (?:public\.)?(\w+)/g)].map((m) => m[1])
    expect(new Set(altered)).toEqual(new Set(['shalom_no_pickup_settings', 'order_shipment_arrivals', 'shalom_no_pickup_detections', 'order_shipment_arrival_capture_failures']))
  })

  it('excludes a guide modified after an arrival, from the append-only history, without touching the correction or the alert', () => {
    expect(code).toMatch(/ev\.event_type = 'status_changed'[\s\S]{0,120}ev\.identifier_version < s\.identifier_version\) THEN 'guide_change_ambiguous'/)
    expect(code).not.toMatch(/FUNCTION public\.(correct_order_shipment_identifier|evaluate_destination_alerts|evaluate_pickup_day15|apply_shipment_poll)/)
  })

  it('only a Shalom date can be eligible; a WACRM observation is stored and nothing more', () => {
    expect(code).toMatch(/a\.date_basis IS NULL OR a\.date_basis NOT IN \('zoned_timestamp', 'calendar_date', 'local_timestamp'\) THEN 'no_reliable_date'/)
    expect(code).toMatch(/shalom_no_pickup_detections_basis CHECK \(date_basis IN \('zoned_timestamp', 'calendar_date', 'local_timestamp'\)\)/)
    expect(code).toMatch(/order_shipment_arrivals_basis CHECK \(date_basis IN \('zoned_timestamp', 'calendar_date', 'local_timestamp', 'first_observation', 'unrecognized'\)\)/)
  })

  it('the capture trigger isolates ONLY class 22/23 errors, records them and never swallows indiscriminately', () => {
    const fn = code.slice(code.indexOf('FUNCTION public.order_shipments_capture_arrival()'), code.indexOf('ALTER FUNCTION public.order_shipments_capture_arrival()'))
    expect(fn).toMatch(/EXCEPTION WHEN data_exception OR integrity_constraint_violation THEN/)
    expect(fn).not.toMatch(/WHEN OTHERS/i)
    expect(fn).toMatch(/INSERT INTO public\.order_shipment_arrival_capture_failures/)
    expect(code).toMatch(/FUNCTION public\.repair_arrival_captures[\s\S]*TO service_role/)
    expect(code).not.toMatch(/GRANT[^;]*repair_arrival_captures[^;]*(authenticated|anon)/i)
  })

  it('PL/pgSQL conditions that start with CASE are parenthesised', () => {
    expect(code).not.toMatch(/\bIF\s+CASE\b/)
  })

  it('nothing in the application or the scheduled scripts runs the detector', () => {
    // every executable file of src and scripts is inspected; only test files (*.test.ts, *.test.tsx, *.spec.ts, *.spec.tsx) are skipped, because
    // contract tests legitimately name the SQL objects they check
    const callers = [...files('src'), ...files('scripts')]
      .filter((f) => /\.(ts|tsx|js|cjs|mjs|sh|d)$/.test(f) && !/\.(test|spec)\.(ts|tsx)$/.test(f))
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

  it('an offset is applied by the parser', () => {
    expect(extractDestinationDate({ status: { destino: { fecha: '2026-07-02T22:00:00-05:00' } }, order: {} })).toBe('2026-07-03T03:00:00.000Z')
  })

  it.each(['05/07/2026', '2026-07-02 10:00:00', '13/07/2026', '2026-07-02', '2026-07-02T10:00:00-05:00'])(
    'the text received reaches last_raw.destino_fecha untouched: %s',
    (fecha) => {
      const body = minimizeSuccessBody({ status: { destino: { completo: true, fecha } }, order: {} })
      expect(summarizeRaw(body).destino_fecha).toBe(fecha)
    },
  )
})

// The two patterns the database uses to trust a text, read from the migration. This checks the patterns only, not the SQL around them.
describe('which date texts the database may trust', () => {
  const patterns = [...sql.matchAll(/v_raw ~ '([^']+)'/g)].map((m) => new RegExp(m[1]))
  const [calendar, local, zoned] = patterns

  it('has exactly a calendar-date, a local-timestamp and a zoned-timestamp pattern', () => expect(patterns).toHaveLength(3))

  it.each(['2026-07-02 10:00:00', '2026-07-02T10:00:00', '2026-07-02 10:00', '2026-07-02 10:00:00.123'])('local time, the form Shalom sends: %s', (t) => {
    expect(local.test(t)).toBe(true)
    expect(calendar.test(t) || zoned.test(t)).toBe(false)
  })

  it.each(['2026-07-02'])('calendar date: %s', (t) => {
    expect(calendar.test(t)).toBe(true)
    expect(zoned.test(t)).toBe(false)
  })

  it.each(['2026-07-02T15:00:00Z', '2026-07-02T22:00:00-05:00', '2026-07-02T22:00-0500', '2026-07-02T15:00:00.123Z'])('with zone: %s', (t) => {
    expect(zoned.test(t)).toBe(true)
    expect(calendar.test(t)).toBe(false)
  })

  it.each(['05/07/2026', '5-7-2026', '2026/07/02', '2026-07-02 15:00:00Z', 'July 2, 2026', '2026', '1783000000', '[obj]'])(
    'neither: %s',
    (t) => expect(patterns.some((p) => p.test(t))).toBe(false),
  )
})
