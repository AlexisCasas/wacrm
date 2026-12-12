// F3-02: create a case only through open_non_pickup_case (migration 20270101000000).
// Never modifies orders, payments, receipts, shipments, stock or notifications.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { resolveLogisticsAccess, denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
const BODY_KEYS = new Set(['order_id', 'reason'])
export interface OpenNonPickupCaseResult {
  case_id: string
  row_version: number
  created: boolean
}
export async function openNonPickupCase(
  ctx: AccountContext,
  admin: Pick<SupabaseClient, 'from' | 'rpc'>,
  raw: unknown,
): Promise<ServiceResult<OpenNonPickupCaseResult>> {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return fail(400, 'invalid_body')
  const body = raw as Record<string, unknown>
  if (Object.keys(body).some(key => !BODY_KEYS.has(key)) ||
      typeof body.order_id !== 'string' || !UUID.test(body.order_id) ||
      typeof body.reason !== 'string' || !body.reason.trim() ||
      body.reason.trim().length > 500) return fail(400, 'invalid_body')

  const access = await resolveLogisticsAccess(ctx)
  if (access.kind !== 'ok') return fail(403, access.kind === 'disabled' ? 'feature_disabled' : 'operational_role_required')
  const denied = await denyUnlessLogisticsInDatabase(ctx)
  if (denied) return fail(denied.status, denied.error)
  const { data: setting, error: settingError } = await admin
    .from('non_pickup_case_settings').select('enabled')
    .eq('account_id', ctx.accountId).maybeSingle()
  if (settingError || (setting as { enabled?: boolean } | null)?.enabled !== true)
    return fail(403, 'feature_disabled')

  const { data, error } = await admin.rpc('open_non_pickup_case', {
    p_account: ctx.accountId, p_actor: ctx.userId,
    p_order: body.order_id, p_reason: body.reason.trim(),
  })
  if (error) {
    if (error.code === '42501') return fail(403, 'forbidden')
    if (error.code === '22023') return fail(400, 'invalid_request')
    console.error('[non-pickup] open RPC error:', error.code)
    return fail(500, 'internal_error')
  }
  if (!data || typeof data !== 'object' || Array.isArray(data))
    return fail(500, 'internal_error')
  const output = data as Record<string, unknown>
  if (output.ok === false) return fail(409, output.reason === 'older_open_episode' ? 'older_open_episode' : 'not_eligible')
  if (output.ok !== true || typeof output.case_id !== 'string' || !UUID.test(output.case_id) ||
      typeof output.created !== 'boolean' || typeof output.row_version !== 'number' ||
      !Number.isSafeInteger(output.row_version) || output.row_version < 1)
    return fail(500, 'internal_error')
  return { ok: true, status: output.created ? 201 : 200,
    body: { case_id: output.case_id, created: output.created, row_version: output.row_version } }
}
