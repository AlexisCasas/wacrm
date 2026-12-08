// F3-NR-03: read-only case event history with the CALLER's RLS identity.
// No privileged event reader; no documents, payments, PII or side effects.
import type { AccountContext } from '@/lib/auth/account'
import { resolveLogisticsAccess, denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { projectNonPickupTimeline, type NonPickupStoredEvent, type NonPickupTimelineItem } from './history-model'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
export interface NonPickupHistoryPage {
  events: NonPickupTimelineItem[]
  next_before_version: number | null
}
export async function readNonPickupHistory(
  ctx: AccountContext,
  caseId: string,
  params: URLSearchParams,
): Promise<ServiceResult<NonPickupHistoryPage>> {
  if (!UUID.test(caseId)) return fail(400, 'invalid_case_id')
  for (const key of params.keys()) {
    if (!['before_version','limit'].includes(key) || params.getAll(key).length !== 1) return fail(400, 'invalid_query')
  }
  const rawLimit = params.get('limit')
  const limit = rawLimit === null ? 25 : Number(rawLimit)
  if (rawLimit !== null && !/^[1-9][0-9]?$/.test(rawLimit)) return fail(400, 'invalid_limit')
  if (!Number.isSafeInteger(limit) || limit < 1 || limit > 50) return fail(400, 'invalid_limit')
  const beforeRaw = params.get('before_version')
  if (beforeRaw !== null && !/^[1-9][0-9]*$/.test(beforeRaw)) return fail(400, 'invalid_cursor')
  const before = beforeRaw === null ? null : Number(beforeRaw)
  if (before !== null && (!Number.isSafeInteger(before) || before < 1)) return fail(400, 'invalid_cursor')

  const access = await resolveLogisticsAccess(ctx)
  if (access.kind !== 'ok') return fail(403, access.kind === 'disabled' ? 'feature_disabled' : 'operational_role_required')
  const denied = await denyUnlessLogisticsInDatabase(ctx)
  if (denied) return fail(denied.status, denied.error)

  // Both lookup and events use caller RLS. A foreign case is indistinguishable
  // from a missing case, even if someone guesses its UUID.
  const { data: found, error: caseError } = await ctx.supabase.from('non_pickup_cases')
    .select('id').eq('account_id', ctx.accountId).eq('id', caseId).maybeSingle()
  if (caseError) return fail(500, 'internal_error')
  if (!found) return fail(404, 'not_found')

  let query = ctx.supabase.from('non_pickup_case_events')
    .select('case_id,version,action,from_status,to_status,actor_user_id,actor_name,actor_area,assigned_name,reason,created_at')
    .eq('account_id', ctx.accountId).eq('case_id', caseId)
  if (before !== null) query = query.lt('version', before)
  const { data, error } = await query.order('version', { ascending: false }).limit(limit + 1)
  if (error || !Array.isArray(data)) return fail(500, 'internal_error')
  const recent = data.slice(0, limit) as NonPickupStoredEvent[]
  // The existing pure projector validates versions and status continuity and
  // emits no actor ID. It expects chronological, not newest-first, events.
  const projected = projectNonPickupTimeline([...recent].reverse(), caseId)
  if (!projected.ok) return fail(500, 'invalid_history')
  const oldest = recent[recent.length - 1]
  return { ok: true, status: 200, body: {
    events: [...projected.items].reverse(),
    next_before_version: data.length > limit && oldest ? oldest.version : null,
  } }
}
