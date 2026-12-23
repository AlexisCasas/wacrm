import { NextResponse } from 'next/server'

import { requireRole, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { readJsonObject, respond } from '@/lib/orders/logistics/http'
import { readScheduleForm } from '@/lib/orders/scheduled-messages/http'
import { cancelScheduledMessage, updateScheduledMessage } from '@/lib/orders/scheduled-messages/service'
import { checkRateLimit, rateLimitResponse } from '@/lib/rate-limit'

type Context = { params: Promise<{ id: string }> }

const limited = (userId: string) => {
  const limit = checkRateLimit(`scheduled-message:${userId}`, { limit: 30, windowMs: 60_000 })
  return limit.success ? null : (rateLimitResponse(limit) as NextResponse)
}

// Edit. Only while still scheduled, and only the version the person saw.
export async function PATCH(request: Request, { params }: Context) {
  try {
    const ctx = await requireRole('agent')
    const refused = limited(ctx.userId)
    if (refused) return refused
    const body = await readScheduleForm(request)
    if (!body.ok) return body.response
    const { id } = await params
    return respond(await updateScheduledMessage(ctx, supabaseAdmin(), id, {
      sendAt: body.text('send_at'), body: body.text('body'), audio: body.audio, version: Number(body.text('version')),
    }))
  } catch (error) {
    return toErrorResponse(error)
  }
}

// Manual cancellation (the row stays, as 'cancelled').
export async function DELETE(request: Request, { params }: Context) {
  try {
    const ctx = await requireRole('agent')
    const refused = limited(ctx.userId)
    if (refused) return refused
    const body = await readJsonObject(request)
    if (!body || !Number.isInteger(body.version)) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })
    const { id } = await params
    return respond(await cancelScheduledMessage(ctx, supabaseAdmin(), id, body.version as number))
  } catch (error) {
    return toErrorResponse(error)
  }
}
