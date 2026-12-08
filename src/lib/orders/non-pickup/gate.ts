// One gate for every non-pickup operation: session account, Logistics / Supervisor area (app and database), then the per-account switch.
// A missing table, missing row or read error all mean disabled. The database re-validates the actor inside every RPC.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { resolveLogisticsAccess, denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { fail } from '@/lib/orders/logistics/documents'

export async function refuseNonPickup(ctx: AccountContext, admin: Pick<SupabaseClient, 'from'>) {
  const access = await resolveLogisticsAccess(ctx)
  if (access.kind !== 'ok') return fail(403, access.kind === 'disabled' ? 'feature_disabled' : 'operational_role_required')
  const denied = await denyUnlessLogisticsInDatabase(ctx)
  if (denied) return fail(denied.status, denied.error)
  const { data, error } = await admin.from('non_pickup_case_settings').select('enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (error || (data as { enabled?: boolean } | null)?.enabled !== true) return fail(403, 'feature_disabled')
  return null
}
