// F3-NR-02: isolated, feature-gated server action boundary.
// Relies on the separately staged apply_non_pickup_case_action RPC.
// Never touches orders, shipments, payments, templates, stock or messages.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { resolveLogisticsAccess, denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'
import { parseNonPickupAction } from './action-input'

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i
type ActionResult = { ok: boolean; changed?: boolean; replayed?: boolean; reason?: string; status?: string; row_version?: number; case_id?: string }

export async function applyNonPickupAction(
  ctx: AccountContext,
  admin: Pick<SupabaseClient, 'from' | 'rpc'>,
  caseId: string,
  raw: unknown,
): Promise<ServiceResult<ActionResult>> {
  if (!UUID.test(caseId)) return fail(400, 'invalid_case_id')
  const parsed = parseNonPickupAction(raw)
  if (!parsed.ok) return fail(400, parsed.reason)
  const access = await resolveLogisticsAccess(ctx)
  if (access.kind !== 'ok') return fail(403, access.kind === 'disabled' ? 'feature_disabled' : 'operational_role_required')
  const denied = await denyUnlessLogisticsInDatabase(ctx)
  if (denied) return fail(denied.status, denied.error)

  // Server-only lookup; missing table, missing row or error = disabled.
  const { data: setting, error: settingError } = await admin
    .from('non_pickup_case_settings')
    .select('enabled')
    .eq('account_id', ctx.accountId)
    .maybeSingle()
  if (settingError || (setting as { enabled?: boolean } | null)?.enabled !== true) return fail(403, 'feature_disabled')

  // Physical proof is not yet verifiable against an approved receipts source.
  // Explicitly fail closed instead of trusting a browser-supplied UUID.
  if (parsed.input.action === 'confirm_return') return fail(403, 'physical_evidence_verification_not_ready')

  const { data, error } = await admin.rpc('apply_non_pickup_case_action', {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_case: caseId,
    p_request_key: parsed.input.requestKey,
    p_expected_version: parsed.input.expectedVersion,
    p_action: parsed.input.action,
    p_reason: parsed.input.reason,
    p_physical_receipt: null,
  })
  if (error) {
    if (error.code === '42501') return fail(403, 'forbidden')
    if (error.code === '22023') return fail(409, 'request_conflict')
    console.error('[non-pickup] action RPC failed:', error.code)
    return fail(500, 'internal_error')
  }
  if (!data || typeof data !== 'object' || Array.isArray(data)) return fail(500, 'internal_error')
  const response = data as Record<string, unknown>
  if (response.ok === false) {
    if (response.reason === 'stale_version' || response.reason === 'invalid_transition') {
      return fail(409, response.reason)
    }
    return fail(403, 'forbidden')
  }
  if (response.ok !== true || typeof response.case_id !== 'string' ||
      response.case_id.toLowerCase() !== caseId.toLowerCase() ||
      !Number.isSafeInteger(response.row_version) ||
      typeof response.changed !== 'boolean' || typeof response.replayed !== 'boolean') {
    return fail(500, 'internal_error')
  }
  return { ok: true, status: 200, body: {
    ok: true, case_id: caseId,
    changed: response.changed, replayed: response.replayed,
    row_version: response.row_version as number,
    ...(typeof response.status === 'string' ? { status: response.status } : {}),
  } }
}
