// Who a not-picked-up case can be referred to: Logistics, Supervisor and people with the limited collections permission (D05).
// Read with the server client AFTER the gate accepted the caller, always filtered by the session's account.
import type { SupabaseClient } from '@supabase/supabase-js'
import type { AccountContext } from '@/lib/auth/account'
import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'

export interface NonPickupAssignee {
  user_id: string
  name: string
  operational_role: 'logistics' | 'supervisor' | 'collections'
}

export async function listNonPickupAssignees(
  ctx: AccountContext, admin: Pick<SupabaseClient, 'from'>,
): Promise<ServiceResult<{ assignees: NonPickupAssignee[] }>> {
  const [profiles, collections] = await Promise.all([
    admin.from('profiles').select('user_id, full_name, operational_role').eq('account_id', ctx.accountId)
      .in('account_role', ['owner', 'admin', 'agent']).order('full_name', { ascending: true }).limit(500),
    admin.from('advance_collections_members').select('user_id').eq('account_id', ctx.accountId).limit(500),
  ])
  if (profiles.error) return fail(500, 'internal_error')
  // Without the 20270103000000 table there is simply no collections member.
  const granted = new Set(((collections.error ? [] : collections.data ?? []) as Array<{ user_id: string }>).map((m) => m.user_id))
  const assignees: NonPickupAssignee[] = []
  for (const p of (profiles.data ?? []) as Array<{ user_id: string; full_name: string | null; operational_role: string | null }>) {
    const area = p.operational_role === 'logistics' || p.operational_role === 'supervisor' ? p.operational_role : granted.has(p.user_id) ? 'collections' : null
    if (area) assignees.push({ user_id: p.user_id, name: p.full_name?.trim() || p.user_id.slice(0, 8), operational_role: area })
  }
  return { ok: true, status: 200, body: { assignees } }
}
