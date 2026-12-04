import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// F3-05B.6 · static guards. The BEHAVIOUR is proven against PostgreSQL by supabase/ci/associate-voucher-cancelled-test.sql and
// associate-voucher-cancelled-concurrency.sh; nothing here replaces them.

const ORIGINAL = readFileSync('supabase/migrations/20261204000004_order_logistics_security_rpcs.sql', 'utf8')
const FIX = readFileSync('supabase/migrations/20261218000000_associate_voucher_cancelled_guard.sql', 'utf8')
const NAME = 'associate_order_document'

const BLOCK = /^[ \t]*-- F3-05B\.6 BEGIN\n[\s\S]*?^[ \t]*-- F3-05B\.6 END\n/gm

function slice(sql: string): string {
  const start = sql.indexOf(`CREATE OR REPLACE FUNCTION public.${NAME}(`)
  const grant = sql.indexOf(`GRANT EXECUTE ON FUNCTION public.${NAME}(`, start)
  expect(start).toBeGreaterThan(-1)
  return sql.slice(start, sql.indexOf(';', grant) + 1)
}
const withoutComments = (sql: string) => sql.replace(/^[ \t]*--.*\n/gm, '').replace(/--.*$/gm, '')

describe('F3-05B.6 migration: a voucher is not attached to, or moved out of, a cancelled order', () => {
  it('replaces exactly one function and nothing else', () => {
    const code = FIX.replace(/--.*$/gm, '')
    expect([...code.matchAll(/CREATE OR REPLACE FUNCTION public\.(\w+)/g)].map((m) => m[1])).toEqual([NAME])
    expect(code).not.toMatch(/CREATE (TABLE|TRIGGER|INDEX|POLICY)|ALTER TABLE|DROP |DELETE FROM/i)
  })

  it('is the original plus only the marked F3-05B.6 lines', () => {
    const fixed = slice(FIX)
    expect(fixed).toMatch(BLOCK)
    expect(withoutComments(fixed.replace(BLOCK, ''))).toBe(withoutComments(slice(ORIGINAL)))
  })

  it('takes both payments locks (target and source) in ONE global order, before the logistics lock and the document row', () => {
    const body = slice(FIX)
    const read = body.indexOf('SELECT x.order_id INTO v_src')
    const ascending = body.indexOf('ELSIF p_order < v_src THEN')
    const logistics = body.indexOf('PERFORM public.order_logistics_lock(p_order)')
    const row = body.indexOf('FOR UPDATE;')
    expect(read).toBeGreaterThan(-1)
    expect(ascending).toBeGreaterThan(read)
    expect(logistics).toBeGreaterThan(ascending)
    expect(row).toBeGreaterThan(logistics)
    // the two branches take the two locks in opposite textual order but the SAME global order (ascending uuid)
    expect(body).toMatch(/ELSIF p_order < v_src THEN\s+PERFORM public\.order_payments_lock\(p_order\);\s+PERFORM public\.order_payments_lock\(v_src\);\s+ELSE\s+PERFORM public\.order_payments_lock\(v_src\);\s+PERFORM public\.order_payments_lock\(p_order\);/)
    // nothing takes a logistics lock and then a payments lock in this function
    expect(body.lastIndexOf('order_payments_lock(')).toBeLessThan(logistics)
  })

  it('re-reads the document under the locks and refuses with stale instead of taking a lock out of order', () => {
    const body = slice(FIX)
    const row = body.indexOf('FOR UPDATE;')
    const stale = body.indexOf("'reason', 'stale'")
    expect(stale).toBeGreaterThan(row)
    expect(body).toMatch(/IF d\.order_id IS DISTINCT FROM v_src THEN/)
  })

  it('refuses a cancelled TARGET or SOURCE after the idempotent and frozen answers and before order_locked, writing nothing', () => {
    const body = slice(FIX)
    const frozen = body.indexOf("'reason', 'frozen'")
    const direct = body.indexOf("'reason', 'direct_locked'")
    const pending = body.indexOf("'reason', 'not_pending'")
    const replay = body.indexOf("'changed', FALSE, 'order_id', p_order")
    const cancelled = body.indexOf("'reason', 'order_cancelled'")
    const locked = body.indexOf("'reason', 'order_locked'")
    const write = body.indexOf('UPDATE public.order_documents SET order_id')
    for (const before of [frozen, direct, pending, replay]) expect(cancelled).toBeGreaterThan(before)
    expect(cancelled).toBeLessThan(locked)
    expect(cancelled).toBeLessThan(write)
    expect(body).toMatch(/c\.order_id = p_order\)\s+OR \(d\.order_id IS NOT NULL AND EXISTS \(SELECT 1 FROM public\.order_cancellations c WHERE c\.account_id = p_account AND c\.order_id = d\.order_id\)\)/)
    const added = withoutComments([...FIX.matchAll(BLOCK)].map((m) => m[0]).join('\n'))
    expect(added).not.toMatch(/\b(INSERT|UPDATE|DELETE)\b/)
  })

  it('keeps ownership and the service-only grant', () => {
    const code = FIX.replace(/--.*$/gm, '')
    const sig = 'associate_order_document\\(UUID, UUID, UUID, UUID, TEXT, JSONB\\)'
    expect(code).toMatch(new RegExp(`ALTER FUNCTION public\\.${sig} OWNER TO postgres;`))
    expect(code).toMatch(new RegExp(`REVOKE ALL ON FUNCTION public\\.${sig} FROM PUBLIC, anon, authenticated;`))
    expect(code).toMatch(new RegExp(`GRANT EXECUTE ON FUNCTION public\\.${sig} TO service_role;`))
    expect(code).not.toMatch(/GRANT EXECUTE[^;]*\b(authenticated|anon|PUBLIC)\b/)
  })
})

describe('F3-05B.6 application contract', () => {
  const bulk = readFileSync('src/lib/orders/logistics/bulk.ts', 'utf8')

  it('the manual association passes the refusal reason through as 409 (order_cancelled, stale)', () => {
    expect(bulk).toMatch(/if \(out\.ok !== true\) return fail\(409, out\.reason \?\? 'rejected'\)/)
  })

  it('the automatic association never forces a refused one: the voucher stays pending for a person', () => {
    expect(bulk).toMatch(/reason: 'association_refused'/)
  })
})
