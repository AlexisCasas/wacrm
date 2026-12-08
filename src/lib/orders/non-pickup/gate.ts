// One gate for every non-pickup operation: session account, Logistics / Supervisor area (app and database) or the limited collections
// permission (D05, database only), then the per-account switch.
// A missing table, missing row or read error all mean disabled. The database re-validates the actor inside every RPC.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { hasMinRole } from '@/lib/auth/roles'
import { resolveLogisticsAccess, denyUnlessLogisticsInDatabase } from '@/lib/orders/logistics/access'
import { fail } from '@/lib/orders/logistics/documents'

/** The limited collections permission, answered by the database with the caller's own identity. Any error means no. */
export async function isCollections(ctx: AccountContext): Promise<boolean> {
  if (!hasMinRole(ctx.role, 'agent')) return false
  const { data, error } = await ctx.supabase.rpc('advance_my_area', { p_account: ctx.accountId })
  return !error && data === 'collections'
}

export async function refuseNonPickup(ctx: AccountContext, admin: Pick<SupabaseClient, 'from'>) {
  const access = await resolveLogisticsAccess(ctx)
  if (access.kind === 'disabled') return fail(403, 'feature_disabled')
  if (access.kind === 'ok') {
    const denied = await denyUnlessLogisticsInDatabase(ctx)
    if (denied) return fail(denied.status, denied.error)
  } else if (!(await isCollections(ctx))) {
    return fail(403, 'operational_role_required')
  }
  const { data, error } = await admin.from('non_pickup_case_settings').select('enabled').eq('account_id', ctx.accountId).maybeSingle()
  if (error || (data as { enabled?: boolean } | null)?.enabled !== true) return fail(403, 'feature_disabled')
  return null
}
