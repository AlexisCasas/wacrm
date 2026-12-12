import { NextResponse } from 'next/server'
import { getCurrentAccount, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { refuseCrossOrigin } from '@/lib/orders/incidents/same-origin'
import { MAX_DOCUMENT_BYTES, UPLOAD_RATE_LIMIT } from '@/lib/orders/logistics/constants'
import { respond } from '@/lib/orders/logistics/http'
import { confirmNonPickupReturn } from '@/lib/orders/non-pickup/return-service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST multipart: file, expected_version, request_key, reason, condition. Logistics confirms the parcel physically came back.
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const refused = refuseCrossOrigin(request, undefined, 'multipart/form-data')
    if (refused) return refused
    const ctx = await getCurrentAccount()
    const rate = checkRateLimit(`non-pickup-return:${ctx.userId}`, UPLOAD_RATE_LIMIT)
    if (!rate.success) return rateLimitResponse(rate) as NextResponse
    if (Number(request.headers.get('content-length') ?? 0) > MAX_DOCUMENT_BYTES + 64 * 1024) {
      return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    }
    const form = await request.formData().catch(() => null)
    const file = form?.get('file')
    if (!form || !(file instanceof File)) return NextResponse.json({ error: 'file_required' }, { status: 400 })
    if (file.size > MAX_DOCUMENT_BYTES) return NextResponse.json({ error: 'file_too_large' }, { status: 413 })
    const field = (name: string) => String(form.get(name) ?? '')
    const { id } = await params
    return respond(await confirmNonPickupReturn(ctx, supabaseAdmin(), id, {
      fileName: file.name,
      bytes: new Uint8Array(await file.arrayBuffer()),
      expectedVersion: Number(field('expected_version')),
      requestKey: field('request_key'),
      reason: field('reason'),
      condition: field('condition'),
    }))
  } catch (error) {
    return toErrorResponse(error)
  }
}
