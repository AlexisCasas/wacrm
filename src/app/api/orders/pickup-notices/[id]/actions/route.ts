import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { respond } from '@/lib/orders/logistics/http'
import { actOnPickupNotice } from '@/lib/orders/pickup-notices/service'

// POST /api/orders/pickup-notices/[id]/actions { action: retry | confirm_sent | confirm_not_sent }   Records a person's decision; never sends.
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const refused = refuseCrossOrigin(request)
    if (refused) return refused
    const ctx = await getCurrentAccount()
    const body = (await request.json().catch(() => null)) as { action?: unknown } | null
    return respond(await actOnPickupNotice(ctx, supabaseAdmin(), (await params).id, body?.action))
  } catch (error) {
    return toErrorResponse(error)
  }
}
