import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { readNoticeHistory } from '@/lib/orders/pickup-notices/service'

// GET /api/orders/pickup-notices/[id]   The history of one notice.
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const ctx = await getCurrentAccount()
    return respond(await readNoticeHistory(ctx, supabaseAdmin(), (await params).id))
  } catch (error) {
    return toErrorResponse(error)
  }
}
