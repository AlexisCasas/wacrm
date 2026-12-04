import { readdirSync, readFileSync, statSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

// F3-02B · static guards. The BEHAVIOUR (eligibility, recipient, deduplication, concurrency, permissions) is proven against PostgreSQL by
// supabase/ci/shalom-pickup-advisor-test.sql and shalom-pickup-advisor-concurrency.sh; nothing here replaces them.

const MIGRATION = 'supabase/migrations/20261212000000_shalom_pickup_advisor_notice.sql'
const code = readFileSync(MIGRATION, 'utf8').replace(/--.*$/gm, '')
// built from parts so that the F3-02A "nothing runs the detector" guard does not read this file as a caller
const EVALUATION = ['shalom', 'no', 'pickup', 'evaluate'].join('_')

function files(dir: string): string[] {
  return readdirSync(dir).flatMap((name) => {
    const path = join(dir, name)
    return statSync(path).isDirectory() ? files(path) : [path]
  })
}

describe('F3-02B migration: one internal notice, off by default', () => {
  it('has its own switch, off, and no default history window', () => {
    expect(code).toMatch(/enabled BOOLEAN NOT NULL DEFAULT FALSE/)
    expect(code).toMatch(/notify_from TIMESTAMPTZ,/)
    expect(code).not.toMatch(/INSERT INTO public\.shalom_pickup_advisor_settings/i)
  })

  it('takes eligibility from the F3-02A evaluation and does not redefine it', () => {
    expect(code.split(EVALUATION).length - 1).toBe(2)
    expect(code.match(/e\.outcome = 'eligible'/g)).toHaveLength(2)
    expect(code).not.toMatch(/FUNCTION public\.\w*(evaluate|alerts|day15|abandonment|apply_shipment)/)
  })

  it('writes only its evidence and the existing internal notifications', () => {
    const written = [...code.matchAll(/INSERT INTO public\.(\w+)/g)].map((m) => m[1])
    expect([...new Set(written)].sort()).toEqual(['notifications', 'shalom_pickup_advisor_notices'])
    expect(code).not.toMatch(/\bUPDATE public\.|DELETE FROM public\./)
    expect(code).not.toMatch(/order_shipment_messages|template_dispatches|whatsapp|pg_net|http_post|cron\.schedule/i)
  })

  it('deduplicates in the database and keeps the notice unlinked', () => {
    expect(code).toMatch(/UNIQUE INDEX[^;]*\(account_id, event_key, recipient_user_id, channel\) WHERE status = 'sent'/)
    expect(code).toMatch(/type <> 'shalom_pickup_advisor' OR \(conversation_id IS NULL AND contact_id IS NULL AND order_id IS NULL AND actor_user_id IS NULL\)/)
    expect(code).not.toMatch(/GRANT[^;]*ON public\.notifications|CREATE POLICY[^;]*ON public\.notifications/)
  })

  it('PL/pgSQL conditions that start with CASE are parenthesised', () => {
    expect(code).not.toMatch(/\bIF\s+CASE\b/)
  })

  it('nothing in the application or the scheduled scripts runs it', () => {
    const callers = [...files('src'), ...files('scripts')]
      .filter((f) => /\.(ts|tsx|js|cjs|mjs|sh|d)$/.test(f) && !f.endsWith('pickup-advisor-contract.test.ts'))
      .filter((f) => /run_shalom_pickup_advisor/.test(readFileSync(f, 'utf8')))
    expect(callers).toEqual([])
  })
})

describe('F3-02B notifications constraints: NOT VALID then VALIDATE in separate migrations', () => {
  const validate = readFileSync('supabase/migrations/20261212000001_shalom_pickup_advisor_validate.sql', 'utf8').replace(/--.*$/gm, '')

  it('adds both constraints NOT VALID and never validates them in the same file', () => {
    expect(code).toMatch(/ADD CONSTRAINT notifications_type_check[\s\S]*?NOT VALID;/)
    expect(code).toMatch(/ADD CONSTRAINT notifications_pickup_advisor_unlinked[\s\S]*?NOT VALID;/)
    expect(code).not.toMatch(/VALIDATE CONSTRAINT/)
  })

  it('the validate file only validates those two constraints', () => {
    const statements = validate.split(';').map((s) => s.trim()).filter(Boolean)
    expect(statements).toEqual([
      'ALTER TABLE public.notifications VALIDATE CONSTRAINT notifications_type_check',
      'ALTER TABLE public.notifications VALIDATE CONSTRAINT notifications_pickup_advisor_unlinked',
    ])
  })
})
