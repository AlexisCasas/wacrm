import { NextResponse } from 'next/server'

import { requireRole, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { respond } from '@/lib/orders/logistics/http'
import { readScheduledAudio } from '@/lib/orders/scheduled-messages/service'

// Listen to a pending audio. The private bucket has no public or signed URL: the bytes come through this access check.
export async function GET(_request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const ctx = await requireRole('agent')
    const { id } = await params
    const result = await readScheduledAudio(ctx, supabaseAdmin(), id)
    if (!result.ok) return respond(result)
    return new NextResponse(result.body.bytes, {
      headers: { 'Content-Type': result.body.mime, 'Cache-Control': 'private, no-store', 'X-Content-Type-Options': 'nosniff' },
    })
  } catch (error) {
    return toErrorResponse(error)
  }
}
