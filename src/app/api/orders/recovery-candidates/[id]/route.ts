import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { authorizeRecovery, getCandidateDetail } from '@/lib/orders/recovery-candidates/service'

// GET /api/orders/recovery-candidates/[id]
// One candidate with its order context, evidence (categories and dates), stored and CURRENT blockers, the late-cancellation request and its history.
// READ-ONLY. The service role is used only for recovery_candidate_blockers, a read-only function that only service_role may execute.
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const auth = await authorizeRecovery()
    if (!auth.ok) return auth.response
    const { id } = await params
    return respond(await getCandidateDetail(auth.ctx, supabaseAdmin(), auth.area, id))
  } catch (error) {
    return toErrorResponse(error)
  }
}
