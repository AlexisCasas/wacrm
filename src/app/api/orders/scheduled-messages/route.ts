import { NextResponse } from 'next/server'

import { requireRole, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { readScheduleForm } from '@/lib/orders/scheduled-messages/http'
import { createScheduledMessage, listScheduledMessages } from '@/lib/orders/scheduled-messages/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

// Scheduled follow-up messages of one order, or of one chat. Access = whoever may work the order's chat today (checked in the service);
// the account and the author come from the session, never from the request.
export async function GET(request: Request) {
  try {
    const ctx = await requireRole('agent')
    const params = new URL(request.url).searchParams
    const conversationId = params.get('conversation_id')
    const target = conversationId ? { conversationId } : (params.get('order_id') ?? '')
    return respond(await listScheduledMessages(ctx, supabaseAdmin(), target))
  } catch (error) {
    return toErrorResponse(error)
  }
}

export async function POST(request: Request) {
  try {
    const ctx = await requireRole('agent')
    const limit = checkRateLimit(`scheduled-message:${ctx.userId}`, { limit: 30, windowMs: 60_000 })
    if (!limit.success) return rateLimitResponse(limit) as NextResponse
    const body = await readScheduleForm(request)
    if (!body.ok) return body.response
    const conversationId = body.text('conversation_id')
    const target = conversationId ? { conversationId } : body.text('order_id')
    return respond(await createScheduledMessage(ctx, supabaseAdmin(), target, {
      sendAt: body.text('send_at'), body: body.text('body'), audio: body.audio, requestKey: body.text('request_key'),
    }))
  } catch (error) {
    return toErrorResponse(error)
  }
}
