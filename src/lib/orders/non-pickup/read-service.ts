// F3-NR-04: fail-closed, read-only candidate lookup. No new writes or notifications.
// The database RPC is STAGED and this route remains disabled until the separately
// reviewed non_pickup_case_settings + age-read migrations are deployed.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { resolveLogisticsAccess, denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { parseNonPickupListQuery } from './list-query'

interface AgeCandidate {
  order_id: string
  arrival_date: string | null
  date_basis: string | null
  outcome: string
  age_bucket: string
  days_since_arrival: number | null
  management_status: string | null
  case_id: string | null
  row_version: number | null
}
export interface NonPickupReadPage {
  cases: AgeCandidate[]
  next_cursor: string | null
}
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const BUCKETS = ['review_offer', 'abandonment_review', 'requires_review', 'not_due', 'not_applicable']
const STATUSES = ['in_review', 'offered', 'referred', 'in_return', 'returned', 'resolved']

export async function readNonPickupCases(
  ctx: AccountContext,
  admin: Pick<SupabaseClient, 'rpc' | 'from'>,
  params: URLSearchParams,
): Promise<ServiceResult<NonPickupReadPage>> {
  const parsed = parseNonPickupListQuery(params)
  if (!parsed.ok) return fail(400, parsed.reason)

  const access = await resolveLogisticsAccess(ctx)
  if (access.kind !== 'ok') return fail(403, access.kind === 'disabled' ? 'feature_disabled' : 'operational_role_required')
  const denied = await denyUnlessLogisticsInDatabase(ctx)
  if (denied) return fail(denied.status, denied.error)

  // The setting does not exist until the reviewed schema is deployed.
  // Missing table, RLS denial or a missing row all mean disabled.
  // This settings table grants no browser SELECT. Read through the privileged
  // server client ONLY after verifying the session identity and Logistics access.
  const { data: setting, error: settingError } = await admin
    .from('non_pickup_case_settings')
    .select('enabled')
    .eq('account_id', ctx.accountId)
    .maybeSingle()
  if (settingError || (setting as { enabled?: boolean } | null)?.enabled !== true) {
    return fail(403, 'feature_disabled')
  }

  const { data, error } = await admin.rpc('list_non_pickup_age_candidates', {
    p_account: ctx.accountId, p_filter: parsed.filter, p_after: parsed.cursor, p_limit: parsed.limit,
  })
  if (error || !Array.isArray(data)) {
    console.error('[non-pickup] age listing unavailable:', error?.code ?? 'invalid_rpc_result')
    return fail(500, 'internal_error')
  }
  // Security boundary: fail closed if the privileged function returns an unexpected shape.
  const rows: AgeCandidate[] = []
  for (const raw of data) {
    if (!raw || typeof raw !== 'object') return fail(500, 'internal_error')
    const item = raw as Record<string, unknown>
    if (typeof item.order_id !== 'string' || !UUID.test(item.order_id) ||
        typeof item.outcome !== 'string' || typeof item.age_bucket !== 'string' ||
        !BUCKETS.includes(item.age_bucket) ||
        (item.management_status !== null && item.management_status !== undefined &&
         (typeof item.management_status !== 'string' || !STATUSES.includes(item.management_status))) ||
        (item.case_id !== null && (typeof item.case_id !== 'string' || !UUID.test(item.case_id))) ||
        (item.row_version !== null && (typeof item.row_version !== 'number' || !Number.isSafeInteger(item.row_version) || item.row_version < 1)) ||
        ((item.case_id === null) !== (item.row_version === null)) ||
        (item.arrival_date !== null && typeof item.arrival_date !== 'string') ||
        (item.days_since_arrival !== null && (typeof item.days_since_arrival !== 'number' || !Number.isSafeInteger(item.days_since_arrival) || item.days_since_arrival < 0))) {
      return fail(500, 'internal_error')
    }
    rows.push({
      order_id: item.order_id,
      arrival_date: item.arrival_date as string | null,
      date_basis: typeof item.date_basis === 'string' ? item.date_basis : null,
      outcome: item.outcome,
      age_bucket: item.age_bucket,
      days_since_arrival: item.days_since_arrival as number | null,
      management_status: (item.management_status ?? null) as string | null,
      case_id: item.case_id as string | null,
      row_version: item.row_version as number | null,
    })
  }
  if (rows.length > parsed.limit + 1) return fail(500, 'internal_error')
  const cases = rows.slice(0, parsed.limit)
  return { ok: true, status: 200, body: {
    cases,
    next_cursor: rows.length > parsed.limit ? cases[cases.length - 1]?.order_id ?? null : null,
  } }
}
