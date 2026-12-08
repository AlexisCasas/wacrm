import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { MAX_DOCUMENT_BYTES, UPLOAD_RATE_LIMIT } from '@/lib/orders/logistics/constants'
import { authorizePayments, respondPayment } from '@/lib/orders/payments/http'
import { listCancellationRefunds, recordCancellationRefund } from '@/lib/orders/payments/refunds'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// F3-03: refunds made outside WACRM for a cancelled order. GET: Logistics / Supervisor. POST multipart: SUPERVISOR only
// (file, request_key, amount, method, operation_number, refunded_on, note). No money is moved.
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorizePayments()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    return respondPayment(await listCancellationRefunds(auth.ctx, supabaseAdmin(), orderId, auth.isSupervisor))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const refused = refuseCrossOrigin(request, undefined, 'multipart/form-data')
    if (refused) return refused
    const auth = await authorizePayments()
    if (!auth.ok) return auth.response
    if (!auth.isSupervisor) return NextResponse.json({ error: 'supervisor_required' }, { status: 403 })
    const rate = checkRateLimit(`cancellation-refund:${auth.ctx.userId}`, UPLOAD_RATE_LIMIT)
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    if (Number(request.headers.get('content-length') ?? 0) > MAX_DOCUMENT_BYTES + 64 * 1024) {
      return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    }
    const form = await request.formData().catch(() => null)
    const file = form?.get('file')
    if (!form || !(file instanceof File)) return NextResponse.json({ error: 'file_required' }, { status: 400 })
    if (file.size > MAX_DOCUMENT_BYTES) return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    const field = (name: string) => String(form.get(name) ?? '')
    const { orderId } = await params
    return respondPayment(await recordCancellationRefund(auth.ctx, supabaseAdmin(), orderId, {
      fileName: file.name,
      bytes: new Uint8Array(await file.arrayBuffer()),
      requestKey: field('request_key'),
      amount: field('amount'),
      method: field('method'),
      operationNumber: field('operation_number'),
      refundedOn: field('refunded_on'),
      note: field('note'),
    }))
  } catch (error) {
    return toErrorResponse(error)
  }
}
