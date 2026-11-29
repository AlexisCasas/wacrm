import { readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

const sql = readFileSync(join(process.cwd(), 'supabase/migrations/20261206000002_order_state_filters.sql'), 'utf8')
// comments explain the design (they mention SECURITY DEFINER on purpose): assertions on behaviour look at code only
const code = sql.split('\n').filter((line) => !line.trim().startsWith('--')).join('\n')
const fn = (name: string) => {
  const start = sql.indexOf(`create or replace function public.${name}`)
  expect(start).toBeGreaterThan(-1)
  const next = sql.indexOf('create or replace function', start + 10)
  return sql.slice(start, next === -1 ? sql.indexOf('revoke all') : next)
}

describe('migration 20261206000002: order state filters (security + shape)', () => {
  it('has a version unique among all SQL migrations', () => {
    const versions = readdirSync(join(process.cwd(), 'supabase/migrations'))
      .filter((name) => name.endsWith('.sql'))
      .map((name) => name.split('_')[0])
    expect(new Set(versions).size).toBe(versions.length)
  })

  it('is one transaction and only creates functions: no table, no column, no data change, no index', () => {
    expect(sql).toMatch(/^begin;/m)
    expect(sql).toMatch(/^commit;/m)
    expect(code.toLowerCase()).not.toMatch(/\b(create table|alter table|drop |insert into|update public\.|delete from|create index|create policy|alter policy)/)
  })

  it('no function is SECURITY DEFINER: the CALLER\'s row-level security applies to every table', () => {
    expect(code.toLowerCase()).not.toContain('security definer')
    expect(code.toLowerCase()).not.toMatch(/set (local )?role|set_config|service_role\)/)
    for (const name of ['confirmed_orders_by_ui_status', 'inbox_conversation_order_states', 'inbox_conversations_by_order_state']) {
      expect(fn(name)).toMatch(/\bstable\b/)
    }
  })

  it('every read-model function is gated by order_logistics_access (commercial / viewer / no area / flag OFF get nothing)', () => {
    expect(fn('confirmed_orders_by_ui_status')).toContain('public.order_logistics_access(p_account_id)')
    expect(fn('inbox_conversation_order_states')).toContain('public.order_logistics_access(p_account_id)')
    // the conversation filter is built on the gated state function
    expect(fn('inbox_conversations_by_order_state')).toContain('public.inbox_conversation_order_states(p_account_id)')
  })

  it('every function is scoped to the account argument', () => {
    expect(fn('confirmed_orders_by_ui_status')).toContain('oc.account_id = p_account_id')
    expect(fn('inbox_conversation_order_states')).toMatch(/oc\.account_id = p_account_id/)
    expect(fn('inbox_conversations_by_order_state')).toContain('c.account_id = p_account_id')
  })

  it('conversation <-> order goes through the contact, with an index lookup per order (LATERAL + OFFSET 0)', () => {
    const f = fn('inbox_conversation_order_states')
    expect(f).toContain('c0.contact_id = oc.contact_id')
    expect(f).toMatch(/offset 0/)
  })

  it('the representative order rule is: open before finalized, most recent, highest id', () => {
    expect(fn('inbox_conversation_order_states')).toContain("order by x0.conversation_id, (st.ui_status = 'finalized'), x0.confirmed_at desc, x0.order_id desc")
  })

  it('Cobranza "balance" = unpaid or partially_paid and a missing financial row never matches a Cobranza filter', () => {
    const f = fn('inbox_conversations_by_order_state')
    expect(f).toContain("p_financial = 'balance' and s.financial_status in ('unpaid', 'partially_paid')")
    expect(f).toContain("p_financial <> 'balance' and s.financial_status = p_financial")
  })

  it('Pedidos Cobranza is a function argument with the existing semantics (balance = unpaid or partially paid, no financial row never matches)', () => {
    const f = fn('confirmed_orders_by_ui_status')
    expect(f).toContain("p_financial = 'balance' and f.financial_status in ('unpaid', 'partially_paid')")
    expect(f).toContain("p_financial <> 'balance' and f.financial_status = p_financial")
    expect(f).toContain('p_financial is null')
  })

  it('anon cannot run any of them; authenticated can', () => {
    for (const signature of ['order_ui_status(text, text, text, text, text)', 'confirmed_orders_by_ui_status(uuid, text, text)', 'inbox_conversation_order_states(uuid, uuid[])', 'inbox_conversations_by_order_state(uuid, text, text)']) {
      expect(sql).toContain(`revoke all on function public.${signature} from public, anon;`)
      expect(sql).toContain(`grant execute on function public.${signature} to authenticated, service_role;`)
    }
  })

  it('never returns DNI or phone: the chip function returns only ids and two status values', () => {
    expect(fn('inbox_conversation_order_states')).toContain('returns table (conversation_id uuid, ui_status text, financial_status text)')
  })
})
