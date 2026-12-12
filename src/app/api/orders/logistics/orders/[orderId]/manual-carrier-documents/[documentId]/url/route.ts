import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { authorize, respond } from '@/lib/orders/logistics/http'
import { manualCarrierSignedUrl } from '@/lib/orders/manual-carrier-documents'

// A short-lived private viewing link. No public storage path or auto-send.
export async function GET(
  _request: Request,
  { params }: { params: Promise<{ orderId: string; documentId: string }> },
) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId, documentId } = await params
    return respond(await manualCarrierSignedUrl(auth.ctx, supabaseAdmin(), orderId, documentId))
  } catch (error) {
    return toErrorResponse(error)
  }
}
