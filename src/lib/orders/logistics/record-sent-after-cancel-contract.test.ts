import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// F3-05B.4 · static guards. The BEHAVIOUR is proven against PostgreSQL by supabase/ci/record-sent-after-cancel-test.sql and record-sent-after-cancel-concurrency.sh; the
// application side by packaging.test.ts with a mocked sender. Nothing here replaces them.

const DISPATCH = readFileSync('supabase/migrations/20261204000007_order_template_dispatch_rpcs.sql', 'utf8')
const FIX = readFileSync('supabase/migrations/20261217000000_record_sent_after_cancellation.sql', 'utf8')
const FUNCTIONS = ['finish_template_dispatch', 'resolve_template_dispatch']

const BLOCK = /^[ \t]*-- F3-05B\.4 BEGIN\n[\s\S]*?^[ \t]*-- F3-05B\.4 END\n/gm

function slice(sql: string, name: string): string {
  const start = sql.indexOf(`CREATE OR REPLACE FUNCTION public.${name}(`)
  const grant = sql.indexOf(`GRANT EXECUTE ON FUNCTION public.${name}(`, start)
  expect(start, `${name} not found`).toBeGreaterThan(-1)
  return sql.slice(start, sql.indexOf(';', grant) + 1)
}
const withoutComments = (sql: string) => sql.replace(/^[ \t]*--.*\n/gm, '').replace(/--.*$/gm, '')

describe('F3-05B.4 migration: a send that already left is recorded even if the order was cancelled', () => {
  it('replaces exactly finish and resolve, nothing else (begin and mark keep refusing a cancelled order)', () => {
    const code = FIX.replace(/--.*$/gm, '')
    expect([...code.matchAll(/CREATE OR REPLACE FUNCTION public\.(\w+)/g)].map((m) => m[1])).toEqual(FUNCTIONS)
    expect(code).not.toMatch(/begin_template_dispatch|mark_template_dispatch_sending|review_order_document|CREATE (TABLE|TRIGGER|INDEX|POLICY)|ALTER TABLE|DROP |DELETE FROM/i)
  })

  it.each(FUNCTIONS)('%s is the original plus only the marked F3-05B.4 lines', (name) => {
    const fixed = slice(FIX, name)
    expect(fixed).toMatch(BLOCK)
    expect(withoutComments(fixed.replace(BLOCK, ''))).toBe(withoutComments(slice(DISPATCH, name)))
  })

  it.each(FUNCTIONS)('%s takes the lock of the cancellation BEFORE the logistics lock and reads the cancellation after both', (name) => {
    const body = slice(FIX, name)
    const payments = body.indexOf('PERFORM public.order_payments_lock(d.order_id)')
    const logistics = body.indexOf('PERFORM public.order_logistics_lock(d.order_id)')
    const read = body.indexOf('v_cancelled := EXISTS')
    expect(payments).toBeGreaterThan(-1)
    expect(logistics).toBeGreaterThan(payments)
    expect(read).toBeGreaterThan(logistics)
  })

  it.each(FUNCTIONS)('%s records the send and returns BEFORE the packaging can be completed when the order is cancelled', (name) => {
    const body = slice(FIX, name)
    const skip = body.indexOf('IF v_cancelled THEN')
    const complete = body.indexOf('PERFORM public.order_logistics_complete_packaging(')
    expect(skip).toBeGreaterThan(-1)
    expect(complete).toBeGreaterThan(skip)
    // the recording of the dispatch (status sent) happens before the skip, so it is kept
    expect(body.indexOf("SET status = 'sent'")).toBeLessThan(skip)
    expect(body.slice(skip, complete)).toMatch(/'order_cancelled', TRUE/)
  })

  it('the added lines write nothing and send nothing', () => {
    const added = withoutComments([...FIX.matchAll(BLOCK)].map((m) => m[0]).join('\n'))
    expect(added).not.toMatch(/\b(INSERT|UPDATE|DELETE)\b/)
    expect(added).not.toMatch(/order_logistics_complete_packaging|order_template_dispatches\b.*SET|order_payments\b|order_shipments\b|conversations|cancel_order_confirmation/)
  })

  it('does not relax what `sent` needs: the wamid requirement and the states are still in the function', () => {
    const finish = slice(FIX, 'finish_template_dispatch')
    expect(finish).toMatch(/RAISE EXCEPTION 'wamid_required'/)
    expect(finish).toMatch(/p_outcome IN \('sent', 'uncertain'\) AND d\.status <> 'sending'/)
    const resolve = slice(FIX, 'resolve_template_dispatch')
    expect(resolve).toMatch(/IF d\.status <> 'uncertain' THEN/)
    // the idempotent repetition is answered before anything else
    expect(finish.indexOf('IF d.status = p_outcome THEN')).toBeLessThan(finish.indexOf("SET status = 'sent'"))
    expect(resolve.indexOf('IF d.resolution = p_resolution THEN')).toBeLessThan(resolve.indexOf("SET status = 'sent'"))
  })

  it('keeps ownership and the service-only grants', () => {
    const code = FIX.replace(/--.*$/gm, '')
    for (const sig of ['finish_template_dispatch\\(UUID, UUID, UUID, TEXT, UUID, TEXT, TEXT, TEXT\\)', 'resolve_template_dispatch\\(UUID, UUID, UUID, TEXT, TEXT\\)']) {
      expect(code).toMatch(new RegExp(`ALTER FUNCTION public\\.${sig} OWNER TO postgres;`))
      expect(code).toMatch(new RegExp(`REVOKE ALL ON FUNCTION public\\.${sig} FROM PUBLIC, anon, authenticated;`))
      expect(code).toMatch(new RegExp(`GRANT EXECUTE ON FUNCTION public\\.${sig} TO service_role;`))
    }
    expect(code).not.toMatch(/GRANT EXECUTE[^;]*\b(authenticated|anon|PUBLIC)\b/)
  })
})

describe('F3-05B.4 application contract', () => {
  const src = readFileSync('src/lib/orders/logistics/packaging.ts', 'utf8')

  it('the network call sits between two separate RPCs: no database lock is held while Meta is called', () => {
    const mark = src.indexOf("rpc('mark_template_dispatch_sending'")
    const send = src.indexOf('sendMessage(ctx.supabase')
    const finish = src.indexOf("await finish('sent'")
    expect(mark).toBeGreaterThan(-1)
    expect(send).toBeGreaterThan(mark)
    expect(finish).toBeGreaterThan(send)
  })

  it('a cancelled order is reported as sent (200, flagged), never retried, never as a failure', () => {
    expect(src).toMatch(/recorded\.order_cancelled === true/)
    expect(src).toMatch(/order_status: 'packing', order_cancelled: true/)
  })
})
