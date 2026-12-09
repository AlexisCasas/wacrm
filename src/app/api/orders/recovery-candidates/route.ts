import { toErrorResponse } from '@/lib/auth/account'
import { respond } from '@/lib/orders/logistics/http'
import { authorizeRecovery, listCandidates } from '@/lib/orders/recovery-candidates/service'

// GET /api/orders/recovery-candidates?status=&reason=&q=<order reference or customer name>&limit=&cursor=
// The recovery-candidates inbox (F3-UI-02). READ-ONLY, caller's client (row-level security), keyset pagination (max 50 per page).
export async function GET(request: Request) {
  try {
    const auth = await authorizeRecovery()
    if (!auth.ok) return auth.response
    return respond(await listCandidates(auth.ctx, auth.visibleFrom, new URL(request.url).searchParams))
  } catch (error) {
    return toErrorResponse(error)
  }
}
