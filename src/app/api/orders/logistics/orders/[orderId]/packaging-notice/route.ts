import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { UPLOAD_RATE_LIMIT } from '@/lib/orders/logistics/constants'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'
import { getPackagingNotice, resolvePackagingNotice, sendPackagingNotice } from '@/lib/orders/logistics/packaging-notice'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// The optional packaging photo of ONE order ("Embalaje"). It never changes the order's logistics status.
//   GET                                                    what the section shows ({ visible: false } for every order outside the feature)
//   POST { action: 'send', request_key }                   sends the photo with its own template; the same key never sends twice
//   POST { action: 'resolve', notice_id, resolution }      a person settles an uncertain send: 'confirmed_sent' | 'confirmed_not_sent'
export async function GET(_request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const { orderId } = await params
    return respond(await getPackagingNotice(auth.ctx, supabaseAdmin(), orderId))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request, { params }: { params: Promise<{ orderId: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const limit = checkRateLimit(`packaging-notice:${auth.ctx.userId}`, UPLOAD_RATE_LIMIT)
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { orderId } = await params
    switch (body.action) {
      case 'send':
        return respond(await sendPackagingNotice(auth.ctx, supabaseAdmin(), orderId, body.request_key))
      case 'resolve':
        return respond(await resolvePackagingNotice(auth.ctx, supabaseAdmin(), orderId, { noticeId: body.notice_id, resolution: body.resolution }))
      default:
        return NextResponse.json({ error: 'invalid_action' }, { status: 400 })
    }
  } catch (error) {
    return toErrorResponse(error)
  }
}
