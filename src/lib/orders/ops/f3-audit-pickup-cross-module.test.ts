import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// F3-01/F3-02 cross-module safety contract, independent of D03/D04/D05/D13.
// Static invariants only. The SQL behavior, recipient selection, and concurrent
// idempotency are covered separately by disposable-Postgres CI suites.
// This guard must never be described as real-VPS QA or Meta delivery validation.
const migrations = {
  audit: readFileSync('supabase/migrations/20261209000000_logistics_incident_detection.sql', 'utf8'),
  pickup: readFileSync('supabase/migrations/20261211000000_shalom_no_pickup_detection.sql', 'utf8'),
  advisor: readFileSync('supabase/migrations/20261212000000_shalom_pickup_advisor_notice.sql', 'utf8'),
}

const stripComments = (sql: string) => sql.replace(/--[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '')

describe('F3-01 + F3-02 cross-module regression: no extra customer sends', () => {
  it('audit and no-pickup detectors do not write messages or operational notifications', () => {
    for (const sql of [migrations.audit, migrations.pickup]) {
      const code = stripComments(sql)
      expect(code).not.toMatch(/\bINSERT\s+INTO\s+(?:public\.)?(?:messages|notifications|order_shipment_messages|order_shipment_alerts)\b/i)
      expect(code).not.toMatch(/\bUPDATE\s+(?:public\.)?(?:messages|notifications|order_shipment_messages|order_shipment_alerts)\b/i)
    }
  })

  it('advisor notices produce internal notifications only, not WhatsApp/template sends', () => {
    const code = stripComments(migrations.advisor)
    expect(code).toMatch(/\bINSERT\s+INTO\s+public\.notifications\s*\(/i)
    expect(code).toMatch(/\bINSERT\s+INTO\s+public\.shalom_pickup_advisor_notices\s*\(/i)
    expect(code).not.toMatch(/\b(?:INSERT\s+INTO|UPDATE)\s+(?:public\.)?(?:messages|order_shipment_messages|template_dispatches)\b/i)
    expect(code).not.toMatch(/\b(?:pg_net|http_post|net\.http_post|send_whatsapp|cron\.schedule)\s*\(/i)
  })

  it('new F3 modules neither replace existing Shalom day-15/20 policies nor attach a new scheduled job', () => {
    const all = Object.values(migrations).map(stripComments).join('\n')
    expect(all).not.toMatch(/\bCREATE\s+OR\s+REPLACE\s+FUNCTION\s+(?:public\.)?(?:evaluate_destination_alerts|evaluate_pickup_day15|evaluate_pickup_abandonment|apply_shipment_poll)\s*\(/i)
    expect(all).not.toMatch(/\b(?:cron\.schedule|pg_cron)\b/i)
    expect(all).not.toMatch(/\b(?:DELETE\s+FROM|TRUNCATE)\s+(?:public\.)?(?:order_shipments|order_shipment_alerts|order_shipment_messages|messages)\b/i)
  })

  it('each effectful F3 runner is service-only, and no grant permits a browser role', () => {
    const runners = [
      [migrations.audit, 'run_logistics_detection', 'UUID, TEXT, INTEGER, TIMESTAMPTZ'],
      [migrations.pickup, 'run_shalom_no_pickup_detection', 'UUID, INTEGER, TIMESTAMPTZ'],
      [migrations.advisor, ['run', 'shalom', 'pickup', 'advisor', 'notices'].join('_'), 'UUID, INTEGER, TIMESTAMPTZ'],
    ] as const

    for (const [sql, name, signature] of runners) {
      const code = stripComments(sql)
      const escape = (s: string) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
      const fn = escape(name) + '\\(' + escape(signature) + '\\)'
      expect(code).toMatch(new RegExp('GRANT\\s+EXECUTE\\s+ON\\s+FUNCTION\\s+public\\.' + fn + '\\s+TO\\s+service_role\\b', 'i'))
      expect(code).not.toMatch(new RegExp('GRANT\\s+EXECUTE\\s+ON\\s+FUNCTION\\s+public\\.' + escape(name) + '\\([^;]+\\)\\s+TO\\s+(?:anon|authenticated|PUBLIC)\\b', 'i'))
    }
  })
})
