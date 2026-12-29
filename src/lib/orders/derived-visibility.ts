import { supabaseAdmin } from '@/lib/flows/admin-client'

// Exceptions to confirmed_orders_visible_from: an order whose chat was EXPLICITLY derived to Comercial, or that is listed by id in
// confirmed_order_list_inclusions, is back in the operational views while it is still operative. Nothing is written and confirmed_at is never
// changed; the cutoff keeps hiding every other old order.
//
//   * The signal is the append-only routing event `derived_to_commercial`, not stage = 'shared': the stage moves again (a new purchase sends the chat
//     back to logistics) and would hide a still pending order, while the event stays.
//   * Only orders that already existed when the chat was derived (confirmed_at <= derived_at).
//   * Not operative (stays hidden): cancelled, administratively closed, finalized (not cleared), manually delivered or delivered by the carrier.
//
// Service role, always scoped to the session's account: it only yields order ids. The orders themselves are still read with the CALLER's client.

const PAGE = 1000
const CHUNK = 100

type Row = Record<string, string | null>

const chunks = <T,>(all: T[]): T[][] => Array.from({ length: Math.ceil(all.length / CHUNK) }, (_, i) => all.slice(i * CHUNK, (i + 1) * CHUNK))

function rows(result: { data: unknown; error: { code?: string } | null }): Row[] {
  if (result.error) throw new Error('derived_visibility_lookup_failed')
  return (result.data ?? []) as Row[]
}

export async function derivedVisibleOrderIds(accountId: string, visibleFrom: string | null): Promise<string[]> {
  if (!visibleFrom) return [] // no cutoff, nothing is hidden
  const db = supabaseAdmin()

  const derivedAt = new Map<string, number>() // conversation -> latest derivation
  for (let from = 0; ; from += PAGE) {
    const page = rows(
      await db.from('conversation_routing_events').select('conversation_id, created_at')
        .eq('account_id', accountId).eq('reason', 'derived_to_commercial')
        .order('created_at', { ascending: true }).order('id', { ascending: true })
        .range(from, from + PAGE - 1),
    )
    for (const e of page) derivedAt.set(e.conversation_id!, Date.parse(e.created_at!))
    if (page.length < PAGE) break
  }

  const candidates: string[] = []
  for (const conversations of chunks([...derivedAt.keys()])) {
    const orders = rows(
      await db.from('order_confirmations').select('id, conversation_id, confirmed_at')
        .eq('account_id', accountId).in('conversation_id', conversations).lt('confirmed_at', visibleFrom),
    )
    for (const o of orders) if (Date.parse(o.confirmed_at!) <= derivedAt.get(o.conversation_id!)!) candidates.push(o.id!)
  }

  for (let from = 0; ; from += PAGE) {
    const page = rows(
      await db.from('confirmed_order_list_inclusions').select('order_id')
        .eq('account_id', accountId).order('order_id', { ascending: true })
        .range(from, from + PAGE - 1),
    )
    for (const r of page) if (!candidates.includes(r.order_id!)) candidates.push(r.order_id!)
    if (page.length < PAGE) break
  }

  const ended = new Set<string>()
  for (const ids of chunks(candidates)) {
    const of = (table: string, columns = 'order_id') => db.from(table).select(columns).eq('account_id', accountId).in('order_id', ids)
    const [cancelled, closed, finalized, delivered, shipments] = await Promise.all([
      of('order_cancellations'),
      of('order_admin_closures'),
      of('order_finalizations').is('cleared_at', null),
      of('order_manual_deliveries'),
      of('order_shipments', 'order_id, logistic_status, tracking_state'),
    ])
    for (const r of [cancelled, closed, finalized, delivered].flatMap(rows)) ended.add(r.order_id!)
    for (const s of rows(shipments)) if (s.logistic_status === 'delivered' || s.tracking_state === 'delivered') ended.add(s.order_id!)
  }

  return candidates.filter((id) => !ended.has(id))
}
