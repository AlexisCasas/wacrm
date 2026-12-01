// ORD-CANCEL-UI-01 on a DISPOSABLE Supabase (real migrations, PostgREST, RLS) with synthetic data only: the real route handlers, called with a real
// signed-in client. Refuses anything that is not a loopback URL.
import { execFileSync } from 'node:child_process'
import { randomUUID } from 'node:crypto'
import { beforeAll, describe, expect, it, vi } from 'vitest'
import { createClient, type SupabaseClient } from '@supabase/supabase-js'

type Caller = { supabase: SupabaseClient; userId: string; accountId: string; role: string }
const session: { current: Caller | null } = { current: null }
vi.mock('@/lib/auth/account', () => ({
  getCurrentAccount: async () => session.current,
  toErrorResponse: (e: Error) => new Response(JSON.stringify({ error: e.message }), { status: 500 }),
}))

import { GET } from '@/app/api/orders/confirmed/route'
import { POST } from '@/app/api/orders/confirmed/[orderId]/exclusion/route'

const URL_ = process.env.NEXT_PUBLIC_SUPABASE_URL!
const DB = process.env.QA_DB_URL!
for (const target of [URL_, DB]) if (!/@?(127\.0\.0\.1|localhost):/.test(target)) throw new Error('QA runs only against a local disposable stack')

const sql = (text: string) => execFileSync('psql', [DB, '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', text]).toString().trim()
const admin = createClient(URL_, process.env.SUPABASE_SERVICE_ROLE_KEY!, { auth: { persistSession: false } })

async function user(name: string): Promise<Caller> {
  const email = `${name}@ord-cancel.qa.test`
  const password = `Qa-${randomUUID()}`
  const created = await admin.auth.admin.createUser({ email, password, email_confirm: true, user_metadata: { full_name: name } })
  if (created.error) throw created.error
  const supabase = createClient(URL_, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!, { auth: { persistSession: false } })
  const signed = await supabase.auth.signInWithPassword({ email, password })
  if (signed.error) throw signed.error
  const userId = created.data.user.id
  return { supabase, userId, accountId: sql(`select account_id from public.profiles where user_id = '${userId}'`), role: 'agent' }
}

/** md5 of every row of every public table except the exclusion table: proves nothing else changed. */
const fingerprint = () => {
  const tables = sql(`select tablename from pg_tables where schemaname = 'public' and tablename <> 'confirmed_order_list_exclusions' order by 1`).split('\n')
  return sql(tables.map((t) => `select '${t}', count(*), md5(coalesce(string_agg(x::text, '|' order by x::text), '')) from public."${t}" x`).join(' union all '))
}

const list = async (who: Caller, query = '') => {
  session.current = who
  const res = await GET(new Request(`http://x/api/orders/confirmed${query}`))
  return { status: res.status, body: (await res.json()) as { orders: Array<{ id: string }>; next_cursor: string | null } }
}
const exclude = async (who: Caller, orderId: string) => {
  session.current = who
  return (await POST(new Request('http://x', { method: 'POST' }), { params: Promise.resolve({ orderId }) })).status
}
const allIds = async (who: Caller, query: string) => {
  const seen: string[] = []
  let cursor: string | null = null
  do {
    const page: Awaited<ReturnType<typeof list>> = await list(who, `?limit=2${query}${cursor ? `&cursor=${cursor}` : ''}`)
    expect(page.status).toBe(200)
    seen.push(...page.body.orders.map((o) => o.id))
    cursor = page.body.next_cursor
  } while (cursor)
  return seen
}
// every way the screen can ask for the list
const VIEWS = ['', '&state=confirmed', '&financial=balance', '&state=confirmed&financial=balance', '&status=held', '&q=Cliente']
const ids = Array.from({ length: 6 }, () => randomUUID())
const oldId = randomUUID()
const otherAccountId = randomUUID()
let logistics: Caller, commercial: Caller, outsider: Caller

const order = (id: string, accountId: string, confirmedAt: string, n: number) =>
  `insert into public.order_confirmations (id, account_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
   values ('${id}', '${accountId}', '${confirmedAt}', 'Cliente ${n}', '900000000', 'Producto QA', 1, 100, 'Lima', 'Vendedor QA', 'QA', '${id}', 'held')`

beforeAll(async () => {
  logistics = await user('logistics-a')
  commercial = await user('commercial-a')
  outsider = await user('logistics-b')
  sql(`update public.profiles set account_id = '${logistics.accountId}', account_role = 'agent' where user_id = '${commercial.userId}'`)
  commercial.accountId = logistics.accountId
  for (const account of [logistics.accountId, outsider.accountId]) {
    sql(`insert into public.order_integration_settings (account_id, logistics_mvp_enabled) values ('${account}', true)
         on conflict (account_id) do update set logistics_mvp_enabled = true`)
  }
  sql(`update public.order_integration_settings set confirmed_orders_visible_from = '2026-11-29T05:00:00Z' where account_id = '${logistics.accountId}'`)
  sql(`update public.profiles set operational_role = 'logistics' where user_id in ('${logistics.userId}', '${outsider.userId}')`)
  sql(`update public.profiles set operational_role = 'commercial' where user_id = '${commercial.userId}'`)
  ids.forEach((id, i) => sql(order(id, logistics.accountId, `2026-11-30T1${i}:00:00Z`, i)))
  sql(order(oldId, logistics.accountId, '2026-11-01T10:00:00Z', 90))
  sql(order(otherAccountId, outsider.accountId, '2026-11-30T10:00:00Z', 91))
})

describe('before any exclusion', () => {
  it.each(VIEWS)('view %j returns every visible order, newest first, cutoff applied', async (view) => {
    expect(await allIds(logistics, view)).toEqual([...ids].reverse())
  })
})

describe('exclusion', () => {
  it('is refused for other accounts, other areas, cut-off and unknown orders, without writing', async () => {
    expect(await exclude(outsider, ids[0])).toBe(404)
    expect(await exclude(logistics, otherAccountId)).toBe(404)
    expect(await exclude(commercial, ids[0])).toBe(403)
    expect(await exclude(logistics, oldId)).toBe(404)
    expect(await exclude(logistics, randomUUID())).toBe(404)
    expect(sql('select count(*) from public.confirmed_order_list_exclusions')).toBe('0')
  })

  it('is idempotent and changes nothing else in the database, Inbox order states included', async () => {
    const inbox = async () => (await logistics.supabase.rpc('inbox_conversation_order_states', { p_account_id: logistics.accountId })).data
    const inboxBefore = await inbox()
    const before = fingerprint()
    // newest, one in the middle of a page boundary, and the oldest visible one
    for (const id of [ids[5], ids[3], ids[0]]) expect(await exclude(logistics, id)).toBe(200)
    const first = sql(`select excluded_by, excluded_at from public.confirmed_order_list_exclusions where order_id = '${ids[5]}'`)
    expect(await exclude(logistics, ids[5])).toBe(200)
    expect(sql(`select excluded_by, excluded_at from public.confirmed_order_list_exclusions where order_id = '${ids[5]}'`)).toBe(first)
    expect(first.startsWith(logistics.userId)).toBe(true)
    expect(sql('select count(*) from public.confirmed_order_list_exclusions')).toBe('3')
    expect(fingerprint()).toBe(before)
    expect(await inbox()).toEqual(inboxBefore)
  })

  it.each(VIEWS)('view %j: excluded before the page is cut (full pages, no gaps)', async (view) => {
    expect(await allIds(logistics, view)).toEqual([ids[4], ids[2], ids[1]])
    const page = await list(logistics, `?limit=2${view}`)
    expect(page.body.orders).toHaveLength(2)
    expect(page.body.next_cursor).not.toBeNull()
  })

  it('does not touch the other account', async () => {
    expect(await allIds(outsider, '')).toEqual([otherAccountId])
    expect((await outsider.supabase.from('confirmed_order_list_exclusions').select('id')).data).toEqual([])
  })

  it('the order stays whole and readable outside the list', async () => {
    const { data } = await logistics.supabase.from('order_confirmations').select('id, order_status, delivery_status').eq('id', ids[5]).single()
    expect(data).toEqual({ id: ids[5], order_status: 'Pedido confirmado', delivery_status: 'held' })
  })

  it('members cannot write the table directly; embeds towards accounts stay unambiguous', async () => {
    const row = { account_id: logistics.accountId, order_id: ids[1], excluded_by: logistics.userId }
    expect((await logistics.supabase.from('confirmed_order_list_exclusions').insert(row)).error?.code).toBe('42501')
    expect((await logistics.supabase.from('confirmed_order_list_exclusions').delete().eq('account_id', logistics.accountId)).error?.code).toBe('42501')
    expect((await admin.from('order_confirmations').select('id, accounts(id)').limit(1)).error).toBeNull()
  })
})
