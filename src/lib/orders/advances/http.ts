import { NextResponse } from 'next/server'

import { getCurrentAccount, type AccountContext } from '@/lib/auth/account'
import { hasMinRole } from '@/lib/auth/roles'
import type { AdvanceArea } from './types'

// One entry point for the advance endpoints. The DATABASE says, with the caller's own identity, which area the person acts in:
// Logistics, Supervisor or the limited collections permission. Nothing the browser sends can widen it, and every RPC checks again.

export type AdvanceAuth = { ok: true; ctx: AccountContext; area: AdvanceArea } | { ok: false; response: NextResponse }

export async function authorizeAdvance(): Promise<AdvanceAuth> {
  const ctx = await getCurrentAccount()
  const refused = (error: string, status = 403) => ({ ok: false as const, response: NextResponse.json({ error }, { status }) })
  if (!hasMinRole(ctx.role, 'agent')) return refused('operational_role_required')
  const { data, error } = await ctx.supabase.rpc('advance_my_area', { p_account: ctx.accountId })
  // A database without the Phase 3 migrations answers "disabled", not an error.
  if (error) return error.code === 'PGRST202' || error.code === '42883' ? refused('feature_disabled') : refused('internal_error', 500)
  if (data !== 'logistics' && data !== 'supervisor' && data !== 'collections') return refused('operational_role_required')
  return { ok: true, ctx, area: data }
}
