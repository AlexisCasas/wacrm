import { toErrorResponse } from '@/lib/auth/account'
import { authorizeShipments, respondShipment } from '@/lib/orders/shalom/http'
import { listOfferOrders } from '@/lib/orders/shalom/service'

// GET /api/orders/shalom/offer   the ids of the orders currently tagged "Ofertar" in the caller's account: a filter of Pedidos Confirmados.
// Read-only, with the caller's own client (RLS), behind the same authorization as the "En abandono" list (Logística / Supervisor, both flags).
export async function GET() {
  try {
    const auth = await authorizeShipments()
    if (!auth.ok) return auth.response
    return respondShipment(await listOfferOrders(auth.ctx))
  } catch (error) {
    return toErrorResponse(error)
  }
}
