import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// F3-05B.1 · static guards. The BEHAVIOUR is proven against PostgreSQL by supabase/ci/manual-delivery-cancelled-test.sql and
// manual-delivery-cancelled-concurrency.sh; nothing here replaces them.

const ORIGINAL = readFileSync('supabase/migrations/20261204000021_order_finalization_pr06.sql', 'utf8')
const FIX = readFileSync('supabase/migrations/20261215000000_manual_delivery_cancelled_guard.sql', 'utf8')

const FN = 'public.mark_order_delivered_manual'

/** From the CREATE to the GRANT of the function, with comments dropped. */
function definition(sql: string): string {
  const start = sql.indexOf(`CREATE OR REPLACE FUNCTION ${FN}`)
  const grant = sql.indexOf(`GRANT EXECUTE ON FUNCTION ${FN}`)
  const end = sql.indexOf(';', grant) + 1
  return sql
    .slice(start, end)
    .replace(/^[ \t]*--.*\n/gm, '')
    .replace(/--.*$/gm, '')
}

const GUARD = /  IF EXISTS \(SELECT 1 FROM public\.order_cancellations c WHERE c\.order_id = p_order AND c\.account_id = p_account\) THEN\n    RETURN jsonb_build_object\('ok', FALSE, 'reason', 'order_cancelled'\);\n  END IF;\n/

describe('F3-05B.1 migration: a cancelled order is not delivered by hand', () => {
  it('replaces exactly one function and nothing else', () => {
    const code = FIX.replace(/--.*$/gm, '')
    expect([...code.matchAll(/CREATE OR REPLACE FUNCTION ([\w.]+)/g)].map((m) => m[1])).toEqual([FN])
    expect(code).not.toMatch(/CREATE (TABLE|TRIGGER|INDEX|POLICY)|ALTER TABLE|DROP |UPDATE public\.|DELETE FROM/i)
  })

  it('is the original function plus ONE check, nothing removed or reordered', () => {
    const fixed = definition(FIX)
    expect(fixed).toMatch(GUARD)
    expect(fixed.replace(GUARD, '')).toBe(definition(ORIGINAL))
  })

  it('checks under the lock the cancellation takes, after the idempotent replay and before anything is written', () => {
    const body = definition(FIX)
    const at = (needle: string) => {
      const i = body.indexOf(needle)
      expect(i, needle).toBeGreaterThan(-1)
      return i
    }
    const lock = at('PERFORM public.order_payments_lock(p_order)')
    const replay = at("'changed', FALSE, 'delivered_at', v_existing.delivered_at")
    const guard = body.search(GUARD)
    const write = at('INSERT INTO public.order_manual_deliveries')
    expect(lock).toBeLessThan(replay)
    expect(replay).toBeLessThan(guard)
    expect(guard).toBeLessThan(write)
    // the cancellation takes the same per-order lock before it writes
    const cancel = readFileSync('supabase/migrations/20261206000000_order_edit_and_cancellation.sql', 'utf8')
    const cancelFn = cancel.slice(cancel.indexOf('CREATE OR REPLACE FUNCTION public.cancel_order_confirmation'))
    expect(cancelFn.indexOf('PERFORM public.order_payments_lock(p_order)')).toBeGreaterThan(-1)
    expect(cancelFn.indexOf('PERFORM public.order_payments_lock(p_order)')).toBeLessThan(cancelFn.indexOf('INSERT INTO public.order_cancellations'))
  })

  it('keeps ownership and the service-only grant', () => {
    const code = FIX.replace(/--.*$/gm, '')
    expect(code).toMatch(/ALTER FUNCTION public\.mark_order_delivered_manual\(UUID, UUID, UUID, TEXT, TIMESTAMPTZ\) OWNER TO postgres;/)
    expect(code).toMatch(/REVOKE ALL ON FUNCTION public\.mark_order_delivered_manual\(UUID, UUID, UUID, TEXT, TIMESTAMPTZ\) FROM PUBLIC, anon, authenticated;/)
    expect(code).toMatch(/GRANT EXECUTE ON FUNCTION public\.mark_order_delivered_manual\(UUID, UUID, UUID, TEXT, TIMESTAMPTZ\) TO service_role;/)
    expect(code).not.toMatch(/GRANT EXECUTE[^;]*\b(authenticated|anon|PUBLIC)\b/)
  })

  it('the application already maps the refusal reason', () => {
    const service = readFileSync('src/lib/orders/payments/service.ts', 'utf8')
    expect(service).toMatch(/order_cancelled: 409/)
  })
})
