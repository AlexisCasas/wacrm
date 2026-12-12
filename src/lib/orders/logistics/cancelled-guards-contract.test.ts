import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// F3-05B.3 · static guards. The BEHAVIOUR is proven against PostgreSQL by supabase/ci/cancelled-dispatch-voucher-test.sql and
// cancelled-dispatch-voucher-concurrency.sh; the send itself by packaging.test.ts with a mocked sender. Nothing here replaces them.

const DISPATCH = readFileSync('supabase/migrations/20261204000007_order_template_dispatch_rpcs.sql', 'utf8')
const LOGISTICS = readFileSync('supabase/migrations/20261204000004_order_logistics_security_rpcs.sql', 'utf8')
const FIX = readFileSync('supabase/migrations/20261216000000_cancelled_order_dispatch_voucher_guards.sql', 'utf8')

const FUNCTIONS: Array<{ name: string; original: string }> = [
  { name: 'begin_template_dispatch', original: DISPATCH },
  { name: 'mark_template_dispatch_sending', original: DISPATCH },
  { name: 'review_order_document', original: LOGISTICS },
]

const BLOCK = /^[ \t]*-- F3-05B\.3 BEGIN\n[\s\S]*?^[ \t]*-- F3-05B\.3 END\n/gm

/** From the CREATE to the GRANT of one function. */
function slice(sql: string, name: string): string {
  const start = sql.indexOf(`CREATE OR REPLACE FUNCTION public.${name}(`)
  const grant = sql.indexOf(`GRANT EXECUTE ON FUNCTION public.${name}(`, start)
  expect(start, `${name} not found`).toBeGreaterThan(-1)
  return sql.slice(start, sql.indexOf(';', grant) + 1)
}
const withoutComments = (sql: string) => sql.replace(/^[ \t]*--.*\n/gm, '').replace(/--.*$/gm, '')

describe('F3-05B.3 migration: a cancelled order does not advance through the dispatch or the voucher review', () => {
  it('replaces exactly three functions and nothing else (finish and resolve are R6e and stay untouched)', () => {
    const code = FIX.replace(/--.*$/gm, '')
    expect([...code.matchAll(/CREATE OR REPLACE FUNCTION public\.(\w+)/g)].map((m) => m[1])).toEqual(FUNCTIONS.map((f) => f.name))
    expect(code).not.toMatch(/finish_template_dispatch|resolve_template_dispatch|CREATE (TABLE|TRIGGER|INDEX|POLICY)|ALTER TABLE|DROP |DELETE FROM/i)
  })

  it.each(FUNCTIONS)('$name is the original plus only the marked F3-05B.3 lines', ({ name, original }) => {
    const fixed = slice(FIX, name)
    expect(fixed).toMatch(BLOCK)
    expect(withoutComments(fixed.replace(BLOCK, ''))).toBe(withoutComments(slice(original, name)))
  })

  it.each(FUNCTIONS)('$name takes the lock of the cancellation before it reads the cancellation, and refuses with order_cancelled', ({ name }) => {
    const body = slice(FIX, name)
    const lock = body.indexOf('PERFORM public.order_payments_lock(')
    const check = body.indexOf('FROM public.order_cancellations c WHERE')
    expect(lock).toBeGreaterThan(-1)
    expect(check).toBeGreaterThan(lock)
    expect(body).toMatch(/'reason', 'order_cancelled'/)
  })

  it.each([
    ['begin_template_dispatch', 2], // the retry of a failed dispatch (R6b) and the first attempt
    ['mark_template_dispatch_sending', 1], // the go-ahead to send (R6a)
    ['review_order_document', 1], // validate, correct and reject (R6c, R6d)
  ])('%s has exactly %i cancellation refusals', (name, count) => {
    expect(slice(FIX, name).match(/'reason', 'order_cancelled'/g)?.length ?? 0).toBe(count)
  })

  it('the lock order is payments then logistics, the same direction as the cancellation (which never takes the logistics lock)', () => {
    for (const { name } of FUNCTIONS.filter((f) => f.name !== 'mark_template_dispatch_sending')) {
      const body = slice(FIX, name)
      expect(body.indexOf('order_payments_lock(')).toBeLessThan(body.indexOf('order_logistics_lock('))
    }
    const cancel = readFileSync('supabase/migrations/20261206000000_order_edit_and_cancellation.sql', 'utf8')
    const cancelFn = cancel.slice(cancel.indexOf('CREATE OR REPLACE FUNCTION public.cancel_order_confirmation'))
    expect(cancelFn.indexOf('order_payments_lock(')).toBeGreaterThan(-1)
    expect(cancelFn.slice(0, cancelFn.indexOf('GRANT EXECUTE'))).not.toMatch(/order_logistics_lock\(/)
  })

  it('a refusal is a plain RETURN: no write is added', () => {
    const added = [...FIX.matchAll(BLOCK)].map((m) => m[0]).join('\n')
    expect(withoutComments(added)).not.toMatch(/\b(INSERT|UPDATE|DELETE)\b/)
  })

  it('keeps ownership and the service-only grants', () => {
    const code = FIX.replace(/--.*$/gm, '')
    for (const sig of [
      'begin_template_dispatch\\(UUID, UUID, UUID, TEXT, TEXT, TEXT\\)',
      'mark_template_dispatch_sending\\(UUID, UUID, UUID\\)',
      'review_order_document\\(UUID, UUID, UUID, TEXT, INTEGER, JSONB\\)',
    ]) {
      expect(code).toMatch(new RegExp(`ALTER FUNCTION public\\.${sig} OWNER TO postgres;`))
      expect(code).toMatch(new RegExp(`REVOKE ALL ON FUNCTION public\\.${sig} FROM PUBLIC, anon, authenticated;`))
      expect(code).toMatch(new RegExp(`GRANT EXECUTE ON FUNCTION public\\.${sig} TO service_role;`))
    }
    expect(code).not.toMatch(/GRANT EXECUTE[^;]*\b(authenticated|anon|PUBLIC)\b/)
  })
})

describe('F3-05B.3 application contract', () => {
  it('the packaging service never sends after a cancellation and closes the claim as failed', () => {
    const src = readFileSync('src/lib/orders/logistics/packaging.ts', 'utf8')
    expect(src).toMatch(/order_cancelled: 409/)
    const mark = src.indexOf("rpc('mark_template_dispatch_sending'")
    const send = src.indexOf('sendMessage(ctx.supabase')
    const cancelled = src.indexOf("=== 'order_cancelled'")
    expect(mark).toBeGreaterThan(-1)
    expect(cancelled).toBeGreaterThan(mark)
    expect(send).toBeGreaterThan(cancelled)
  })

  it('the voucher review maps the reason to 409', () => {
    expect(readFileSync('src/lib/orders/logistics/review.ts', 'utf8')).toMatch(/order_cancelled: 409/)
  })
})
