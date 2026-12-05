import type { NonPickupListFilter } from './list-model'

// Server-side contract for a future Logistics-only read endpoint.
// Filtering must happen in the DB BEFORE pagination; never load N shipments,
// then filter the client-side slice (that would omit eligible older items).
// No account/role/actor is accepted as a query parameter. The session owns
// account identity and the existing Logistics access resolver gates reads.
export const NON_PICKUP_PAGE_LIMIT = 25
export const NON_PICKUP_MAX_PAGE_LIMIT = 50

const FILTERS: readonly NonPickupListFilter[] = [
  'active', 'review_offer', 'abandonment_review', 'resolved', 'requires_review',
]
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

export type NonPickupListQuery =
  | { ok: true; filter: NonPickupListFilter; limit: number; cursor: string | null }
  | { ok: false; reason: 'invalid_filter' | 'invalid_limit' | 'invalid_cursor' | 'unsupported_parameter' }

/** Strict allowlist: session account, permission, timing and read cursor are never supplied by the browser. */
export function parseNonPickupListQuery(params: URLSearchParams): NonPickupListQuery {
  for (const key of params.keys()) {
    if (!['filter', 'limit', 'cursor'].includes(key)) return { ok: false, reason: 'unsupported_parameter' }
    if (params.getAll(key).length !== 1) return { ok: false, reason: 'unsupported_parameter' }
  }
  const value = params.get('filter') ?? 'active'
  if (!FILTERS.some(f => f === value)) return { ok: false, reason: 'invalid_filter' }
  const rawLimit = params.get('limit')
  if (rawLimit !== null && !/^[1-9][0-9]?$/.test(rawLimit)) return { ok: false, reason: 'invalid_limit' }
  const limit = rawLimit === null ? NON_PICKUP_PAGE_LIMIT : Number(rawLimit)
  if (limit > NON_PICKUP_MAX_PAGE_LIMIT) return { ok: false, reason: 'invalid_limit' }
  const cursor = params.get('cursor')
  if (cursor !== null && !UUID_RE.test(cursor)) return { ok: false, reason: 'invalid_cursor' }
  return { ok: true, filter: value as NonPickupListFilter, limit, cursor }
}
