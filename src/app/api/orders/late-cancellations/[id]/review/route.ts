import { toErrorResponse } from '@/lib/auth/account'
import { authorizeLateCancellations } from '@/lib/orders/late-cancellation/service'
import { previewLateCancellationReview } from '@/lib/orders/late-cancellation/review-preview-service'
import { respond } from '@/lib/orders/logistics/http'

// F3-03B informational review only. No mutation, approval or refund.
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const auth = await authorizeLateCancellations()
    if (!auth.ok) return auth.response
    const { id } = await params
    return respond(await previewLateCancellationReview(auth.ctx, id))
  } catch (error) {
    return toErrorResponse(error)
  }
}
