import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { parseView, readPickupNotices } from '@/lib/orders/pickup-notices/service'

// GET /api/orders/pickup-notices?view=all|blocked|ready|sent|failed|excluded   Read-only; disabled for every account by default.
export async function GET(request: Request) {
  try {
    const ctx = await getCurrentAccount()
    return respond(await readPickupNotices(ctx, supabaseAdmin(), parseView(new URL(request.url).searchParams.get('view'))))
  } catch (error) {
    return toErrorResponse(error)
  }
}
