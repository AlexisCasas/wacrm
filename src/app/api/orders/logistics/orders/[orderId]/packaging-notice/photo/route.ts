import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { UPLOAD_RATE_LIMIT } from '@/lib/orders/logistics/constants'
import { authorize, respond } from '@/lib/orders/logistics/http'
import { uploadPackagingPhoto } from '@/lib/orders/logistics/packaging-notice'
import { PACKAGING_PHOTO_MAX_BYTES } from '@/lib/orders/logistics/packaging-notice-shared'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// POST multipart/form-data: file (JPG / PNG, 5 MB), request_key. Private storage; replaces the previous photo until a send starts.
export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`packaging-notice:${auth.ctx.userId}`, UPLOAD_RATE_LIMIT)
    if (!limit.success) return rateLimitResponse(limit) as NextResponse

    const tooLarge = () => NextResponse.json({ error: 'photo_too_large', max_bytes: PACKAGING_PHOTO_MAX_BYTES }, { status: 413 })
    const declared = Number(request.headers.get('content-length') ?? 0)
    if (Number.isFinite(declared) && declared > PACKAGING_PHOTO_MAX_BYTES + 64 * 1024) return tooLarge()
    let form: FormData
    try {
      form = await request.formData()
    } catch {
      return NextResponse.json({ error: 'invalid_form' }, { status: 400 })
    }
    const file = form.get('file')
    if (!(file instanceof File)) return NextResponse.json({ error: 'file_required' }, { status: 400 })
    if (file.size > PACKAGING_PHOTO_MAX_BYTES) return tooLarge()
    const requestKey = form.get('request_key')

    const { orderId } = await params
    return respond(
      await uploadPackagingPhoto(auth.ctx, supabaseAdmin(), orderId, {
        fileName: file.name,
        bytes: new Uint8Array(await file.arrayBuffer()),
        requestKey: typeof requestKey === 'string' ? requestKey.trim() : null,
      }),
    )
  } catch (error) {
    return toErrorResponse(error)
  }
}
