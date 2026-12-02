import { readFileSync } from 'node:fs'
import { join } from 'node:path'

import { describe, expect, it } from 'vitest'

// Static guarantees of 20261219000000_order_voucher_drafts.sql (the behaviour is proven by supabase/ci/order-voucher-drafts-test.sql on a disposable
// database in CI). The migration must stay ADDITIVE: no historic row is rewritten and the existing RPCs are not redefined.

const sql = readFileSync(join(process.cwd(), 'supabase/migrations/20261219000000_order_voucher_drafts.sql'), 'utf8')
const code = sql.replace(/--.*$/gm, '')

describe('voucher drafts migration', () => {
  it('does not rewrite, delete or truncate any row', () => {
    expect(code).not.toMatch(/\bDELETE\s+FROM\b/i)
    expect(code).not.toMatch(/\bTRUNCATE\b/i)
    expect(code).not.toMatch(/\bDROP\s+TABLE\b/i)
    // The only UPDATE in the file is the single-row, id-scoped state change inside the transition function (no backfill of historic rows).
    expect(code.match(/\bUPDATE\s+public\./gi) ?? []).toHaveLength(1)
    expect(code).toMatch(/UPDATE public\.order_documents SET status = v_target WHERE id = p_doc;/)
  })

  it('does not redefine the existing voucher RPCs: a draft stays inert because they already refuse any non pending_review status', () => {
    for (const fn of ['register_order_document', 'review_order_document', 'begin_document_ocr', 'complete_document_ocr', 'fail_document_ocr', 'associate_order_document', 'start_order_packaging']) {
      expect(code, fn).not.toMatch(new RegExp(`FUNCTION\\s+public\\.${fn}\\b`, 'i'))
    }
  })

  it('every new RPC is SECURITY DEFINER with a pinned search_path and callable by service_role only', () => {
    for (const fn of ['save_order_voucher_draft', 'submit_order_voucher_draft', 'discard_order_voucher_draft']) {
      expect(code).toMatch(new RegExp(`REVOKE ALL ON FUNCTION public\\.${fn}\\([^)]*\\) FROM PUBLIC, anon, authenticated;`))
      expect(code).toMatch(new RegExp(`GRANT EXECUTE ON FUNCTION public\\.${fn}\\([^)]*\\) TO service_role;`))
    }
    expect(code).toMatch(/REVOKE ALL ON FUNCTION public\.order_voucher_draft_transition\([^)]*\) FROM PUBLIC, anon, authenticated, service_role;/)
    expect((code.match(/SECURITY DEFINER/g) ?? []).length).toBeGreaterThanOrEqual(4)
    expect((code.match(/SET search_path = public/g) ?? []).length).toBeGreaterThanOrEqual(5)
  })

  it('only a draft can be discarded and only a draft can be sent: the transition refuses any other state', () => {
    expect(code).toMatch(/IF d\.status <> 'draft' THEN\s+RETURN jsonb_build_object\('ok', FALSE, 'reason', 'not_draft'/)
  })

  it('discarded is terminal (frozen) and a draft can only go to review or discarded', () => {
    expect(code).toMatch(/IF OLD\.status IN \('validated', 'rejected', 'superseded', 'active', 'discarded'\)/)
    expect(code).toMatch(/NEW\.status NOT IN \('pending_review', 'discarded'\)/)
  })

  it('rebuilds the event vocabulary from the CURRENT constraint (later migrations extended it) instead of a hard-coded list', () => {
    expect(code).toMatch(/pg_get_constraintdef/)
    expect(code).not.toMatch(/'packaging_completed'/)
  })

  it('has a documented rollback that never deletes rows', () => {
    const rollback = readFileSync(join(process.cwd(), 'docs/orders/voucher-drafts/ROLLBACK.sql'), 'utf8')
    expect(rollback.replace(/--.*$/gm, '')).not.toMatch(/\bDELETE\s+FROM\b|\bTRUNCATE\b/i)
  })
})
