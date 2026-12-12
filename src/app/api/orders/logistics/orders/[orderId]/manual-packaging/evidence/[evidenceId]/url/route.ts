import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, respond } from '@/lib/orders/logistics/http'
import { manualPackagingEvidenceSignedUrl } from '@/lib/orders/manual-packaging-evidence'

// Read-only preview of one packed-parcel photo (session account/role + RLS). GET only, no write flag needed.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string; evidenceId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId, evidenceId } = await params
    return respond(await manualPackagingEvidenceSignedUrl(auth.ctx, supabaseAdmin(), orderId, evidenceId))
  } catch (error) { return toErrorResponse(error) }
}
