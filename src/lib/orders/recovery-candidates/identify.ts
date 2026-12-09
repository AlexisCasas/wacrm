// F3-04A · "look for candidates now": a person of Logistics or Supervisor asks; nothing schedules it.
// Identification only RECORDS why an order deserves a review (never a reservation, sale, refund, cancellation or message).
// One database call per order, so no lock is held across the batch.
import type { SupabaseClient } from '@supabase/supabase-js'

import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'

export const IDENTIFY_BATCH = 50

export interface IdentifyResult {
  evaluated: number
  created: number
  failed: number
  /** True when the batch was full: asking again may find more. */
  more: boolean
}

export async function identifyCandidatesNow(ctx: AccountContext, admin: Pick<SupabaseClient, 'rpc'>): Promise<ServiceResult<IdentifyResult>> {
  const targets = await admin.rpc('list_recovery_identification_targets', { p_account: ctx.accountId, p_actor: ctx.userId, p_limit: IDENTIFY_BATCH })
  if (targets.error) {
    if (targets.error.code === '42501') return targets.error.message === 'feature_disabled' ? fail(403, 'feature_disabled') : fail(403, 'forbidden')
    console.error('[recovery-candidates] targets failed:', targets.error.code)
    return fail(500, 'internal_error')
  }
  const orders = (targets.data ?? []) as Array<{ order_id: string }>
  const result: IdentifyResult = { evaluated: 0, created: 0, failed: 0, more: orders.length === IDENTIFY_BATCH }
  for (const { order_id } of orders) {
    const { data, error } = await admin.rpc('identify_recovery_candidates', { p_account: ctx.accountId, p_actor: ctx.userId, p_order: order_id })
    if (error || (data as { ok?: boolean } | null)?.ok !== true) {
      result.failed += 1
      continue
    }
    result.evaluated += 1
    result.created += ((data as { candidates?: Array<{ created?: boolean }> }).candidates ?? []).filter((c) => c.created).length
  }
  return { ok: true, status: 200, body: result }
}
