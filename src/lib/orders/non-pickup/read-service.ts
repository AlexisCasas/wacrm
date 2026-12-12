// F3-02: shared Logistics list of non-picked-up orders. Read only; the account and the actor come from the session.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { refuseNonPickup } from './gate'
import { parseNonPickupListQuery } from './list-query'

export interface NonPickupRow {
  row_id: string
  order_id: string
  case_id: string | null
  row_version: number | null
  management_status: string | null
  assigned_name: string | null
  carrier: string
  customer_name: string | null
  product: string | null
  destination: string | null
  guide_masked: string | null
  arrival_date: string | null
  days_since_arrival: number | null
  age_bucket: string
  situation: string
}
export interface NonPickupReadPage {
  cases: NonPickupRow[]
  next_cursor: string | null
  viewer_area: 'logistics' | 'supervisor' | 'collections'
}
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const BUCKETS = ['review_offer', 'abandonment_review', 'requires_review', 'not_due', 'not_applicable']
const STATUSES = ['in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved']
const text = (value: unknown) => (typeof value === 'string' ? value : null)
const uuid = (value: unknown): value is string => typeof value === 'string' && UUID.test(value)
const count = (value: unknown, min: number) => typeof value === 'number' && Number.isSafeInteger(value) && value >= min

export async function readNonPickupCases(
  ctx: AccountContext,
  admin: Pick<SupabaseClient, 'rpc' | 'from'>,
  params: URLSearchParams,
): Promise<ServiceResult<NonPickupReadPage>> {
  const parsed = parseNonPickupListQuery(params)
  if (!parsed.ok) return fail(400, parsed.reason)
  const refused = await refuseNonPickup(ctx, admin)
  if (refused) return refused

  const { data: profile } = await ctx.supabase.from('profiles').select('operational_role')
    .eq('account_id', ctx.accountId).eq('user_id', ctx.userId).maybeSingle()
  const role = (profile as { operational_role?: string } | null)?.operational_role
  // The gate already accepted the caller: neither operational area means the collections permission.
  const viewerArea = role === 'supervisor' ? 'supervisor' as const : role === 'logistics' ? 'logistics' as const : 'collections' as const

  const { data, error } = await admin.rpc('list_non_pickup_tracking', {
    p_account: ctx.accountId, p_actor: ctx.userId, p_filter: parsed.filter, p_status: parsed.status, p_assignee: parsed.assignee,
    p_carrier: parsed.carrier, p_search: parsed.search, p_arrived_from: parsed.from, p_arrived_to: parsed.to,
    p_after: parsed.cursor, p_limit: parsed.limit,
  })
  if (error || !Array.isArray(data) || data.length > parsed.limit + 1) {
    console.error('[non-pickup] listing unavailable:', error?.code ?? 'invalid_rpc_result')
    return fail(500, 'internal_error')
  }
  // Fail closed on an unexpected shape and copy only the known fields.
  const rows: NonPickupRow[] = []
  for (const raw of data) {
    const item = (raw ?? {}) as Record<string, unknown>
    if (!uuid(item.row_id) || !uuid(item.order_id) || typeof item.situation !== 'string' ||
        typeof item.age_bucket !== 'string' || !BUCKETS.includes(item.age_bucket) ||
        (item.case_id !== null && !uuid(item.case_id)) ||
        (item.row_version !== null && !count(item.row_version, 1)) || ((item.case_id === null) !== (item.row_version === null)) ||
        (item.management_status !== null && !STATUSES.includes(item.management_status as string)) ||
        (item.days_since_arrival !== null && !count(item.days_since_arrival, 0))) {
      return fail(500, 'internal_error')
    }
    rows.push({
      row_id: item.row_id, order_id: item.order_id, case_id: item.case_id as string | null,
      row_version: item.row_version as number | null, management_status: item.management_status as string | null,
      assigned_name: text(item.assigned_name), carrier: item.carrier === 'shalom' ? 'shalom' : 'other',
      customer_name: text(item.customer_name), product: text(item.product), destination: text(item.destination),
      guide_masked: text(item.guide_masked), arrival_date: text(item.arrival_date),
      days_since_arrival: item.days_since_arrival as number | null, age_bucket: item.age_bucket, situation: item.situation,
    })
  }
  const cases = rows.slice(0, parsed.limit)
  return { ok: true, status: 200, body: {
    cases,
    next_cursor: rows.length > parsed.limit ? cases[cases.length - 1]?.row_id ?? null : null,
    viewer_area: viewerArea,
  } }
}
