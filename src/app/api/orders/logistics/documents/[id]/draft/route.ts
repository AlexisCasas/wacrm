import { NextResponse } from 'next/server'

import { toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/flows/admin-client'
import { transitionDraft } from '@/lib/orders/logistics/drafts'
import { authorize, readJsonObject, respond } from '@/lib/orders/logistics/http'

// POST /api/orders/logistics/documents/[id]/draft   JSON { action: 'submit' | 'discard', expected_row_version? }
//   submit   sends a DRAFT to review (the existing review flow takes over; nothing is validated or advanced here)
//   discard  deletes a DRAFT (logical deletion + the private file). A voucher in review / validated / rejected is refused (409 not_draft).
// Actor and account come from the session; the database re-validates flag, area, role, ownership, state and the packaging lock, atomically.
export async function POST(request: Request, { params }: { params: Promise<{ id: string }> }) {
  try {
    const auth = await authorize()
    if (!auth.ok) return auth.response
    const body = await readJsonObject(request)
    if (!body) return NextResponse.json({ error: 'invalid_body' }, { status: 400 })

    const { id } = await params
    return respond(await transitionDraft(auth.ctx, supabaseAdmin(), id, { action: body.action, expectedRowVersion: body.expected_row_version }))
  } catch (error) {
    return toErrorResponse(error)
  }
}
