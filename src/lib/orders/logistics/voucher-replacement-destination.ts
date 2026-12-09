import type { SupabaseClient } from '@supabase/supabase-js'

import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import { fail, mapRpcError, type ServiceResult } from '@/lib/orders/logistics/documents'
import { isUuid } from '@/lib/orders/logistics/files'

type Caller = Pick<LogisticsCaller, 'userId' | 'accountId'>

export interface AuthorizeDestinationInput {
  orderId: unknown
  candidateId: unknown
  candidateVersion: unknown
  logisticsVersion: unknown
  shipmentVersion: unknown
  reason: unknown
  customerConfirmed: unknown
}

export interface AuthorizedDestination {
  authorization_id: string
  changed: boolean
  /** A supervisor's authorization is NOT an activated voucher or edited order. */
  activated: false
}

const validVersion = (v: unknown): v is number =>
  typeof v === 'number' && Number.isSafeInteger(v) && v >= 1

/** SQL is the authority for eligibility, account isolation, role and versioning. */
export async function authorizeReplacementDestination(
  ctx: Caller,
  admin: SupabaseClient,
  input: AuthorizeDestinationInput,
): Promise<ServiceResult<AuthorizedDestination>> {
  return authorize('authorize_shalom_voucher_destination', ctx, admin, input)
}

/** SHALOM-VR-10: same contract (Supervisor, reason, customer confirmation, exact versions) for a different recipient DNI. */
export async function authorizeReplacementRecipient(
  ctx: Caller,
  admin: SupabaseClient,
  input: AuthorizeDestinationInput,
): Promise<ServiceResult<AuthorizedDestination>> {
  return authorize('authorize_shalom_voucher_recipient', ctx, admin, input)
}

async function authorize(
  rpc: 'authorize_shalom_voucher_destination' | 'authorize_shalom_voucher_recipient',
  ctx: Caller,
  admin: SupabaseClient,
  input: AuthorizeDestinationInput,
): Promise<ServiceResult<AuthorizedDestination>> {
  if (!isUuid(input.orderId) || !isUuid(input.candidateId)) return fail(400, 'invalid_id')
  if (!validVersion(input.candidateVersion) || !validVersion(input.logisticsVersion) ||
      (input.shipmentVersion !== null && !validVersion(input.shipmentVersion))) {
    return fail(400, 'invalid_version')
  }
  if (typeof input.reason !== 'string' || input.reason.trim().length < 10 ||
      input.reason.trim().length > 300 || input.customerConfirmed !== true) {
    return fail(400, 'reason_and_customer_ack_required')
  }

  const { data, error } = await admin.rpc(rpc, {
    p_account: ctx.accountId,
    p_actor: ctx.userId,
    p_order: input.orderId,
    p_candidate: input.candidateId,
    p_expected_candidate_version: input.candidateVersion,
    p_expected_logistics_version: input.logisticsVersion,
    p_expected_shipment_version: input.shipmentVersion,
    p_reason: input.reason.trim(),
    p_ack_customer: true,
  })
  if (error) return mapRpcError(error)
  const out = (data ?? {}) as {
    ok?: boolean
    reason?: string
    changed?: boolean
    authorization_id?: string
  }
  if (!out.ok) {
    const code = out.reason ?? 'authorization_refused'
    return fail(code === 'feature_disabled' ? 403 : code === 'not_found' ? 404 : 409, code)
  }
  if (!isUuid(out.authorization_id)) return fail(500, 'internal_error')
  return {
    ok: true,
    status: 200,
    body: { authorization_id: out.authorization_id, changed: out.changed === true, activated: false },
  }
}
