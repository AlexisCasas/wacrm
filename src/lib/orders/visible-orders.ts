import { derivedVisibleOrderIds } from '@/lib/orders/derived-visibility'

/** The account's cutoff plus its derived exceptions, on any order_confirmations-shaped query. */
export async function visibleOrdersFilter(accountId: string, visibleFrom: string | null): Promise<<Q>(query: Q) => Q> {
  const ids = await derivedVisibleOrderIds(accountId, visibleFrom)
  return <Q,>(query: Q): Q => {
    if (!visibleFrom) return query
    const q = query as unknown as { gte(column: string, value: string): unknown; or(filters: string): unknown }
    // PostgREST ANDs repeated or= parameters, so this composes with the search and cursor filters.
    return (ids.length === 0 ? q.gte('confirmed_at', visibleFrom) : q.or(`confirmed_at.gte.${visibleFrom},id.in.(${ids.join(',')})`)) as Q
  }
}
