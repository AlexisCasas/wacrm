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
import { GET as CONVERSATION_FINANCIALS } from '@/app/api/orders/payments/conversation/route'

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
// Eight synthetic orders (index = age, 7 is the newest). Logistics state and Cobranza status are fixed per index.
const PROCESSED = [1, 4, 5, 7] // the others are 'confirmed'
const PARTIAL = [3, 4, 5]
const PAID = [6, 7] // the others are 'unpaid'
const EXCLUDED = [7, 5, 3, 0]
const ids = Array.from({ length: 8 }, () => randomUUID())
const all = ids.map((_, i) => i)
const unpaid = all.filter((i) => !PARTIAL.includes(i) && !PAID.includes(i))
const balance = all.filter((i) => !PAID.includes(i))
const confirmed = all.filter((i) => !PROCESSED.includes(i))
const both = (a: number[], b: number[]) => a.filter((i) => b.includes(i))
// every way the screen can ask for the list, with the orders that match it BEFORE any exclusion
const VIEWS: Array<[string, number[]]> = [
  ['', all],
  ['&status=held', all],
  ['&state=confirmed', confirmed],
  ['&state=processed', PROCESSED],
  ['&state=in_transit', []],
  ['&financial=balance', balance],
  ['&financial=unpaid', unpaid],
  ['&financial=partially_paid', PARTIAL],
  ['&financial=paid', PAID],
  ['&q=Cliente', all],
  ['&q=Producto&financial=balance', balance],
  ['&q=Cliente&state=processed', PROCESSED],
  ['&state=confirmed&financial=balance', both(confirmed, balance)],
  ['&state=processed&financial=paid', both(PROCESSED, PAID)],
  ['&q=Cliente&state=processed&financial=partially_paid&status=held', both(PROCESSED, PARTIAL)],
]
const newestFirst = (indexes: number[]) => [...indexes].sort((a, b) => b - a).map((i) => ids[i])
const remaining = (indexes: number[]) => newestFirst(indexes.filter((i) => !EXCLUDED.includes(i)))
const oldId = randomUUID()
const otherAccountId = randomUUID()
// a chat linked to the newest order (one of the removed ones): the Inbox must keep seeing it
const contactId = randomUUID()
const conversationId = randomUUID()
let logistics: Caller, commercial: Caller, outsider: Caller

const order = (id: string, accountId: string, confirmedAt: string, n: number, chat?: { contactId: string; conversationId: string }) =>
  `insert into public.order_confirmations (id, account_id, confirmed_at, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status, contact_id, conversation_id)
   values ('${id}', '${accountId}', '${confirmedAt}', 'Cliente ${n}', '900000000', 'Producto QA', 1, 100, 'Lima', 'Vendedor QA', 'QA', '${id}', 'held',
   ${chat ? `'${chat.contactId}', '${chat.conversationId}'` : 'null, null'})`

/** A voucher document (made the order's current one) and, optionally, a dispatch of the customer voucher template for it. Disposable data. */
function voucherAndNotice(orderId: string, who: Caller, document: 'validated' | 'pending_review', dispatch: string | null, kind = 'voucher', messageId: string | null = null) {
  const doc = randomUUID()
  const validated = document === 'validated'
  const parts = [
    `insert into public.order_documents (id, account_id, order_id, kind, status, association, version, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, reviewed_data, validated_by, validated_at, uploaded_by)
     values ('${doc}', '${who.accountId}', '${orderId}', 'voucher', '${document}', 'direct', ${validated ? `(select coalesce(max(version), 0) + 1 from public.order_documents where order_id = '${orderId}')` : 'null'}, '${doc}', 'account-${who.accountId}/${doc}.pdf', 'qa.pdf', 'application/pdf', 10, '${'0'.repeat(64)}', 'upload',
     ${validated ? `'{}'::jsonb, '${who.userId}', now()` : 'null, null, null'}, '${who.userId}')`,
    `update public.order_logistics set voucher_document_id = '${doc}' where order_id = '${orderId}'`,
  ]
  if (dispatch) {
    parts.push(`insert into public.order_customer_template_dispatches (account_id, order_id, voucher_document_id, kind, status, conversation_id, template_name, template_language, actor_user_id, message_row_id)
      values ('${who.accountId}', '${orderId}', '${doc}', '${kind}', '${dispatch}', '${conversationId}', 'qa_voucher', 'es', '${who.userId}', ${messageId ? `'${messageId}'` : 'null'})`)
  }
  return parts.join(';\n')
}

beforeAll(async () => {
  logistics = await user('logistics-a')
  commercial = await user('commercial-a')
  outsider = await user('logistics-b')
  sql(`update public.profiles set account_id = '${logistics.accountId}', account_role = 'agent' where user_id = '${commercial.userId}'`)
  commercial.accountId = logistics.accountId
  for (const account of [logistics.accountId, outsider.accountId]) {
    sql(`insert into public.order_integration_settings (account_id, logistics_mvp_enabled) values ('${account}', true)
         on conflict (account_id) do update set logistics_mvp_enabled = true`)
    // Payments on: only then are order_financials rows created (insert trigger) and readable (row-level policy).
    sql(`insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${account}', true)`)
  }
  sql(`update public.order_integration_settings set confirmed_orders_visible_from = '2026-11-29T05:00:00Z' where account_id = '${logistics.accountId}'`)
  sql(`update public.profiles set operational_role = 'logistics' where user_id in ('${logistics.userId}', '${outsider.userId}')`)
  sql(`update public.profiles set operational_role = 'commercial' where user_id = '${commercial.userId}'`)
  sql(`insert into public.contacts (id, user_id, account_id, phone, name) values ('${contactId}', '${logistics.userId}', '${logistics.accountId}', '900000000', 'Cliente 7');
       insert into public.conversations (id, user_id, account_id, contact_id) values ('${conversationId}', '${logistics.userId}', '${logistics.accountId}', '${contactId}');
       -- a confirmed order hands its chat to Logistics; without a routing row it is "commercial" and Logistics cannot see it
       insert into public.conversation_routing (conversation_id, account_id, stage) values ('${conversationId}', '${logistics.accountId}', 'logistics')`)
  ids.forEach((id, i) => sql(order(id, logistics.accountId, `2026-11-30T1${i}:00:00Z`, i, i === 7 ? { contactId, conversationId } : undefined)))
  // Disposable database only: the states are forced directly, skipping the business triggers and the document requirement of 'packing'.
  const list_ = (indexes: number[]) => indexes.map((i) => `'${ids[i]}'`).join(',')
  sql(`alter table public.order_logistics drop constraint order_logistics_status_shape;
       alter table public.order_logistics disable trigger user;
       insert into public.order_logistics (order_id, account_id, status) select id, account_id, 'packing' from public.order_confirmations where id in (${list_(PROCESSED)});
       alter table public.order_documents disable trigger user;
       ${PROCESSED.map((i) => voucherAndNotice(ids[i], logistics, 'validated', 'sent')).join(';\n')};
       alter table public.order_documents enable trigger user;
       alter table public.order_logistics enable trigger user;
       alter table public.order_financials disable trigger user;
       update public.order_financials set financial_status = 'partially_paid', paid_confirmed = 40 where order_id in (${list_(PARTIAL)});
       update public.order_financials set financial_status = 'paid', paid_confirmed = 100, paid_at = now() where order_id in (${list_(PAID)});
       alter table public.order_financials enable trigger user`)
  sql(`insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${logistics.accountId}', true)`)
  sql(order(oldId, logistics.accountId, '2026-11-01T10:00:00Z', 90))
  sql(order(otherAccountId, outsider.accountId, '2026-11-30T10:00:00Z', 91))
  // guard against vacuous checks: every order has its collections row
  expect(sql('select count(*) from public.order_financials')).toBe('10')
})

describe('before any exclusion', () => {
  it.each(VIEWS)('view %j returns every matching order, newest first, cutoff applied', async (view, matching) => {
    expect(await allIds(logistics, view)).toEqual(newestFirst(matching))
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
    const chatFinancials = async () => {
      session.current = logistics
      const res = await CONVERSATION_FINANCIALS(new Request(`http://x/api/orders/payments/conversation?conversation_id=${conversationId}`))
      expect(res.status).toBe(200)
      return ((await res.json()) as { orders: Array<{ order_id: string }> }).orders
    }
    const chatBefore = await chatFinancials()
    expect(inboxBefore).toHaveLength(1)
    expect(chatBefore.map((o) => o.order_id)).toEqual([ids[7]])
    const before = fingerprint()
    // the newest, ones around page boundaries and the oldest visible one
    for (const i of EXCLUDED) expect(await exclude(logistics, ids[i])).toBe(200)
    const first = sql(`select excluded_by, excluded_at from public.confirmed_order_list_exclusions where order_id = '${ids[7]}'`)
    expect(await exclude(logistics, ids[7])).toBe(200)
    expect(sql(`select excluded_by, excluded_at from public.confirmed_order_list_exclusions where order_id = '${ids[7]}'`)).toBe(first)
    expect(first.startsWith(logistics.userId)).toBe(true)
    expect(sql('select count(*) from public.confirmed_order_list_exclusions')).toBe('4')
    expect(fingerprint()).toBe(before)
    expect(await inbox()).toEqual(inboxBefore)
    expect(await chatFinancials()).toEqual(chatBefore)
  })

  it.each(VIEWS)('view %j: excluded before the page is cut (full pages, no gaps)', async (view, matching) => {
    const expected = remaining(matching)
    expect(await allIds(logistics, view)).toEqual(expected)
    const page = await list(logistics, `?limit=2${view}`)
    expect(page.body.orders.map((o) => o.id)).toEqual(expected.slice(0, 2))
    expect(page.body.next_cursor !== null).toBe(expected.length > 2)
  })

  it('searching an excluded order by name or id finds nothing, with any filter', async () => {
    for (const query of [`q=Cliente 7`, `q=${ids[7]}`, `q=${ids[7]}&state=processed&financial=paid`]) {
      expect((await list(logistics, `?${query}`)).body.orders).toEqual([])
    }
  })

  it('does not touch the other account', async () => {
    expect(await allIds(outsider, '')).toEqual([otherAccountId])
    expect((await outsider.supabase.from('confirmed_order_list_exclusions').select('id')).data).toEqual([])
  })

  it('the order stays whole and readable outside the list', async () => {
    const { data } = await logistics.supabase.from('order_confirmations').select('id, order_status, delivery_status').eq('id', ids[7]).single()
    expect(data).toEqual({ id: ids[7], order_status: 'Pedido confirmado', delivery_status: 'held' })
  })

  it('members cannot write the table directly; embeds towards accounts stay unambiguous', async () => {
    const row = { account_id: logistics.accountId, order_id: ids[1], excluded_by: logistics.userId }
    expect((await logistics.supabase.from('confirmed_order_list_exclusions').insert(row)).error?.code).toBe('42501')
    expect((await logistics.supabase.from('confirmed_order_list_exclusions').delete().eq('account_id', logistics.accountId)).error?.code).toBe('42501')
    expect((await admin.from('order_confirmations').select('id, accounts(id)').limit(1)).error).toBeNull()
  })
})

// ORD-STATUS-UI-01: the label sent with each row (TypeScript mapping over RLS reads) against the SQL state filter. Runs last: it writes shipments.
describe('calculated state of each row', () => {
  const STATES = ['confirmed', 'processed', 'in_transit', 'at_destination', 'not_found', 'finalized'] as const
  const byState = async (state: string) => {
    session.current = logistics
    const res = await GET(new Request(`http://x/api/orders/confirmed?limit=50&state=${state}`))
    expect(res.status).toBe(200)
    return ((await res.json()) as { orders: Array<{ id: string; ui_status: string }> }).orders
  }
  const everyRowIsLabelled = async () => {
    const seen: Record<string, string> = {}
    for (const state of STATES) {
      for (const row of await byState(state)) {
        expect(row.ui_status).toBe(state)
        seen[row.id] = state
      }
    }
    session.current = logistics
    const all = (await (await GET(new Request('http://x/api/orders/confirmed?limit=50'))).json()) as { orders: Array<{ id: string; ui_status: string }> }
    expect(Object.fromEntries(all.orders.map((o) => [o.id, o.ui_status]))).toEqual(seen)
    return seen
  }

  it('confirmed and processed (logistics only), removed orders still hidden', async () => {
    expect(await everyRowIsLabelled()).toEqual({ [ids[1]]: 'processed', [ids[2]]: 'confirmed', [ids[4]]: 'processed', [ids[6]]: 'confirmed' })
  })

  it('carrier states take precedence over logistics', async () => {
    // Disposable database only: shipment rows written directly, as the carrier poller would leave them.
    const shipment = (i: number, logistic: string | null, tracking: string, extra = 'null, null, 0, null') =>
      `('${ids[i]}', '${logistics.accountId}', '1234567${i}', 'QA${i}Z', ${logistic ? `'${logistic}'` : 'null'}, '${tracking}', ${extra}, '${logistics.userId}')`
    sql(`alter table public.order_shipments disable trigger user;
         insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, last_error_kind, last_error_code, destination_episode, destination_entered_at, created_by) values
         ${shipment(1, 'in_transit', 'active')},
         ${shipment(2, 'at_destination', 'active', 'null, null, 1, now()')},
         ${shipment(4, 'delivered', 'delivered')},
         ${shipment(6, null, 'requires_attention', "'order', 'not_found', 0, null")};
         alter table public.order_shipments enable trigger user`)
    expect(await everyRowIsLabelled()).toEqual({ [ids[1]]: 'in_transit', [ids[2]]: 'at_destination', [ids[4]]: 'finalized', [ids[6]]: 'not_found' })
  })
})

// Option B: processed only with a validated voucher AND its template sent. Account B, which no list assertion above enumerates any more.
describe('processed = voucher validated AND voucher template sent for it', () => {
  const orders: Record<string, string> = {}
  const labels = async (who: Caller) => {
    const { data, error } = await who.supabase.rpc('order_ui_states', { p_account_id: who.accountId, p_order_ids: Object.values(orders) })
    expect(error).toBeNull()
    const byId = new Map((data as Array<{ order_id: string; ui_status: string }>).map((r) => [r.order_id, r.ui_status]))
    return Object.fromEntries(Object.entries(orders).map(([name, id]) => [name, byId.get(id)]))
  }
  const logisticsRow = (id: string, status: string) => `insert into public.order_logistics (order_id, account_id, status) values ('${id}', '${outsider.accountId}', '${status}')`
  const contact = randomUUID()
  const chat = randomUUID()
  const add = (name: string, n: number, linked = false) => {
    orders[name] = randomUUID()
    sql(order(orders[name], outsider.accountId, `2026-11-30T12:${n}:00Z`, 200 + n, linked ? { contactId: contact, conversationId: chat } : undefined))
  }

  beforeAll(() => {
    const message = randomUUID()
    const delivered = randomUUID()
    sql(`insert into public.contacts (id, user_id, account_id, phone, name) values ('${contact}', '${outsider.userId}', '${outsider.accountId}', '911111111', 'Cliente QA B');
         insert into public.conversations (id, user_id, account_id, contact_id) values ('${chat}', '${outsider.userId}', '${outsider.accountId}', '${contact}');
         insert into public.conversation_routing (conversation_id, account_id, stage) values ('${chat}', '${outsider.accountId}', 'logistics');
         insert into public.messages (id, conversation_id, sender_type, content_type, status) values ('${message}', '${chat}', 'agent', 'template', 'failed'), ('${delivered}', '${chat}', 'agent', 'template', 'delivered')`)
    const names = ['validatedOnly', 'sentOnly', 'both', 'failed', 'claimed', 'sending', 'uncertain', 'personConfirmed', 'deliveryFailed', 'delivered', 'summaryOnly', 'packingWithout', 'packingWith', 'readyWithout', 'oldVoucher', 'sameContactSent', 'sameContactOther']
    names.forEach((name, n) => add(name, 10 + n, name.startsWith('sameContact')))
    sql(`alter table public.order_logistics disable trigger user; alter table public.order_documents disable trigger user`)
    const seed = (name: string, status: string, document: 'validated' | 'pending_review', dispatch: string | null, kind = 'voucher', messageId: string | null = null) =>
      sql(`${logisticsRow(orders[name], status)}; ${voucherAndNotice(orders[name], outsider, document, dispatch, kind, messageId)}`)
    seed('validatedOnly', 'voucher_validated', 'validated', null)
    seed('sentOnly', 'pending_voucher', 'pending_review', 'sent')
    seed('both', 'voucher_validated', 'validated', 'sent')
    for (const status of ['failed', 'claimed', 'sending', 'uncertain']) seed(status, 'voucher_validated', 'validated', status)
    seed('personConfirmed', 'voucher_validated', 'validated', 'sent')
    seed('deliveryFailed', 'voucher_validated', 'validated', 'sent', 'voucher', message)
    seed('delivered', 'voucher_validated', 'validated', 'sent', 'voucher', delivered)
    seed('summaryOnly', 'voucher_validated', 'validated', 'sent', 'summary')
    seed('packingWithout', 'packing', 'validated', null)
    seed('packingWith', 'packing', 'validated', 'sent')
    seed('readyWithout', 'ready_for_dispatch', 'validated', null)
    // sent for a voucher that was later replaced by a new validated one
    seed('oldVoucher', 'voucher_validated', 'validated', 'sent')
    sql(`update public.order_documents set status = 'superseded' where order_id = '${orders.oldVoucher}'; ${voucherAndNotice(orders.oldVoucher, outsider, 'validated', null)}`)
    seed('sameContactSent', 'voucher_validated', 'validated', 'sent')
    seed('sameContactOther', 'voucher_validated', 'validated', null)
    sql(`alter table public.order_logistics enable trigger user; alter table public.order_documents enable trigger user`)
  })

  const EXPECTED = {
    validatedOnly: 'confirmed', sentOnly: 'confirmed', both: 'processed', failed: 'confirmed', claimed: 'confirmed', sending: 'confirmed', uncertain: 'confirmed',
    personConfirmed: 'processed', deliveryFailed: 'confirmed', delivered: 'processed', summaryOnly: 'confirmed', packingWithout: 'confirmed', packingWith: 'processed',
    readyWithout: 'confirmed', oldVoucher: 'confirmed', sameContactSent: 'processed', sameContactOther: 'confirmed',
  }

  it('labels follow both conditions, per order', async () => {
    expect(await labels(outsider)).toEqual(EXPECTED)
  })

  it('the filter and the Inbox agree with the labels', async () => {
    for (const state of ['confirmed', 'processed']) {
      const { data } = await outsider.supabase.rpc('confirmed_orders_by_ui_status', { p_account_id: outsider.accountId, p_status: state, p_financial: null }).select('id')
      const got = new Set((data as Array<{ id: string }>).map((r) => r.id))
      for (const [name, expected] of Object.entries(EXPECTED)) expect([name, got.has(orders[name])]).toEqual([name, expected === state])
    }
    const inbox = await outsider.supabase.rpc('inbox_conversation_order_states', { p_account_id: outsider.accountId, p_conversation_ids: [chat] })
    const representative = (inbox.data as Array<{ ui_status: string }>)[0]
    expect(representative.ui_status).toBe(EXPECTED.sameContactOther) // the newest of the two orders of that chat
  })

  it('the other account and a person without the area get nothing', async () => {
    const foreign = await logistics.supabase.rpc('order_ui_states', { p_account_id: outsider.accountId, p_order_ids: Object.values(orders) })
    expect(foreign.data).toEqual([])
    const probe = await logistics.supabase.rpc('order_voucher_notice_sent', { p_account_id: outsider.accountId, p_order_id: orders.both })
    expect(probe.data).toBe(false)
    const own = await commercial.supabase.rpc('order_voucher_notice_sent', { p_account_id: commercial.accountId, p_order_id: ids[1] })
    expect(own.data).toBe(false)
  })

  it('send first, validate later; and the real send functions: failure, retry, success, repeat', async () => {
    // order of events does not matter: the voucher of "sentOnly" gets validated now
    sql(`alter table public.order_logistics disable trigger user; alter table public.order_documents disable trigger user;
         update public.order_documents set status = 'validated', version = 1, reviewed_data = '{}'::jsonb, validated_by = '${outsider.userId}', validated_at = now() where order_id = '${orders.sentOnly}';
         update public.order_logistics set status = 'voucher_validated' where order_id = '${orders.sentOnly}';
         alter table public.order_logistics enable trigger user; alter table public.order_documents enable trigger user`)
    expect((await labels(outsider)).sentOnly).toBe('processed')

    sql(`insert into public.order_logistics_settings (account_id, voucher_customer_template_name, voucher_customer_template_language) values ('${outsider.accountId}', 'qa_voucher', 'es')
         on conflict (account_id) do update set voucher_customer_template_name = 'qa_voucher', voucher_customer_template_language = 'es'`)
    const target = orders.sameContactOther
    const base = { p_account: outsider.accountId, p_actor: outsider.userId }
    const call = async (name: string, args: Record<string, unknown>) => {
      const { data, error } = await admin.rpc(name, { ...base, ...args })
      expect(error).toBeNull()
      return data as { ok: boolean; dispatch_id: string; reason?: string; attempt?: number }
    }
    const attempt = async (outcome: 'failed' | 'sent') => {
      const claim = await call('begin_order_customer_template', { p_order: target, p_kind: 'voucher' })
      expect(claim.ok).toBe(true)
      expect((await labels(outsider)).sameContactOther).toBe('confirmed') // claimed is not sent
      await call('mark_order_customer_template_sending', { p_dispatch: claim.dispatch_id })
      expect((await labels(outsider)).sameContactOther).toBe('confirmed') // sending is not sent
      await call('finish_order_customer_template', { p_dispatch: claim.dispatch_id, p_outcome: outcome })
      return claim
    }
    await attempt('failed')
    expect((await labels(outsider)).sameContactOther).toBe('confirmed')
    expect((await attempt('sent')).attempt).toBe(2)
    expect((await labels(outsider)).sameContactOther).toBe('processed')
    const repeat = await call('begin_order_customer_template', { p_order: target, p_kind: 'voucher' })
    expect([repeat.ok, repeat.reason]).toEqual([false, 'already_sent'])
    expect(sql(`select count(*) from public.order_customer_template_dispatches where order_id = '${target}'`)).toBe('1')
  })

  it('carrier "at origin" alone is not processed (with both conditions it is); later carrier states keep their precedence', async () => {
    sql(`insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${outsider.accountId}', true) on conflict (account_id) do update set shalom_tracking_enabled = true;
         alter table public.order_shipments disable trigger user;
         insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, logistic_status, tracking_state, created_by) values
           ('${orders.readyWithout}', '${outsider.accountId}', '7654321', 'QAB1', 'at_origin', 'active', '${outsider.userId}'),
           ('${orders.packingWithout}', '${outsider.accountId}', '7654322', 'QAB2', 'in_transit', 'active', '${outsider.userId}'),
           ('${orders.packingWith}', '${outsider.accountId}', '7654323', 'QAB3', 'at_origin', 'active', '${outsider.userId}'),
           ('${orders.validatedOnly}', '${outsider.accountId}', '7654324', 'QAB4', 'at_origin', 'active', '${outsider.userId}');
         alter table public.order_shipments enable trigger user`)
    const got = await labels(outsider)
    expect([got.readyWithout, got.validatedOnly, got.packingWith, got.packingWithout]).toEqual(['confirmed', 'confirmed', 'processed', 'in_transit'])
    // the filter agrees with the labels
    for (const state of ['confirmed', 'processed']) {
      const { data } = await outsider.supabase.rpc('confirmed_orders_by_ui_status', { p_account_id: outsider.accountId, p_status: state, p_financial: null }).select('id')
      const ids_ = new Set((data as Array<{ id: string }>).map((r) => r.id))
      expect([ids_.has(orders.readyWithout), ids_.has(orders.packingWith)]).toEqual(state === 'confirmed' ? [true, false] : [false, true])
    }
  })
})
