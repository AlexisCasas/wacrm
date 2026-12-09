import { toErrorResponse, getCurrentAccount } from '@/lib/auth/account'
import { respond } from '@/lib/orders/logistics/http'
import { readNonPickupHistory } from '@/lib/orders/non-pickup/history-service'

// Read only and default-off through non_pickup_cases RLS. No service_role used.
export async function GET(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const ctx = await getCurrentAccount()
    const { id } = await params
    return respond(await readNonPickupHistory(ctx, id, new URL(request.url).searchParams))
  } catch (error) {
    return toErrorResponse(error)
  }
}
