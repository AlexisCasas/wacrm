import { NextResponse } from 'next/server'
import { requireRole, toErrorResponse } from '@/lib/auth/account'
import { supabaseAdmin } from '@/lib/automations/admin-client'
import { validateInteractivePayload } from '@/lib/whatsapp/interactive'
import { canConfigurePaymentMarker } from '@/lib/inbox/quick-reply-payment-marker'

// Update / delete a single quick reply. Quick replies are account-
// shared, so every mutation is scoped by `account_id` (the service-role
// client bypasses the agent-gated RLS, so both the role check and the
// account scope are enforced here).

export async function PATCH(
  request: Request,
  { params }: { params: Promise<{ id: string }> },
) {
  const { id } = await params
  let ctx
  try {
    ctx = await requireRole('agent')
  } catch (err) {
    return toErrorResponse(err)
  }

  const body = await request.json().catch(() => null)
  if (!body) return NextResponse.json({ error: 'Invalid JSON' }, { status: 400 })

  const update: Record<string, unknown> = {}
  if (typeof body.title === 'string') {
    const title = body.title.trim()
    if (!title) return NextResponse.json({ error: 'title cannot be empty' }, { status: 400 })
    update.title = title
  }

  // When `kind` is supplied (e.g. the editor flips Text ↔ Interactive), it
  // drives which content column is authoritative and the other is cleared —
  // otherwise a switched row keeps a stale payload the picker mis-routes on.
  if ('kind' in body) {
    if (body.kind !== 'text' && body.kind !== 'interactive') {
      return NextResponse.json({ error: 'kind must be "text" or "interactive"' }, { status: 400 })
    }
    update.kind = body.kind
    if (body.kind === 'interactive') {
      const result = validateInteractivePayload(body.interactive_payload)
      if (!result.ok) return NextResponse.json({ error: result.error }, { status: 400 })
      update.interactive_payload = body.interactive_payload
      update.content_text = null
    } else {
      const text = typeof body.content_text === 'string' ? body.content_text : ''
      if (!text.trim()) {
        return NextResponse.json(
          { error: 'content_text is required for text quick replies' },
          { status: 400 },
        )
      }
      update.content_text = text
      update.interactive_payload = null
    }
  } else {
    // No kind change — allow partial edits of whichever field the row uses.
    if ('content_text' in body) update.content_text = body.content_text ?? null
    if ('interactive_payload' in body) {
      if (body.interactive_payload != null) {
        const result = validateInteractivePayload(body.interactive_payload)
        if (!result.ok) {
          return NextResponse.json({ error: result.error }, { status: 400 })
        }
      }
      update.interactive_payload = body.interactive_payload ?? null
    }
  }

  // POST-FIX-02: the "marks Pago pendiente" flag. Only owner/admin/supervisor of the account may change it,
  // only text quick replies may carry it, and an edit of a flagged reply by anyone else clears it (the text it
  // vouched for is no longer the same).
  const privileged = await canConfigurePaymentMarker(supabaseAdmin(), ctx)
  const { data: current } = await supabaseAdmin().from('quick_replies')
    .select('kind, mark_payment_pending').eq('id', id).eq('account_id', ctx.accountId).maybeSingle()
  if (!current) return NextResponse.json({ error: 'not_found' }, { status: 404 })
  const resultingKind = (update.kind as string | undefined) ?? current.kind
  if ('mark_payment_pending' in body) {
    if (typeof body.mark_payment_pending !== 'boolean') {
      return NextResponse.json({ error: 'mark_payment_pending must be a boolean' }, { status: 400 })
    }
    if (body.mark_payment_pending !== current.mark_payment_pending) {
      if (!privileged) return NextResponse.json({ error: 'payment_marker_not_authorized' }, { status: 403 })
      if (body.mark_payment_pending && resultingKind !== 'text') {
        return NextResponse.json({ error: 'payment_marker_text_only' }, { status: 400 })
      }
      update.mark_payment_pending = body.mark_payment_pending
    }
  } else if (current.mark_payment_pending && !privileged &&
    ('content_text' in body || 'interactive_payload' in body || 'kind' in body)) {
    update.mark_payment_pending = false
  } else if (current.mark_payment_pending && update.kind === 'interactive') {
    update.mark_payment_pending = false
  }

  if (Object.keys(update).length === 0) {
    return NextResponse.json({ ok: true })
  }

  const { error } = await supabaseAdmin()
    .from('quick_replies')
    .update(update)
    .eq('id', id)
    .eq('account_id', ctx.accountId)
  if (error) return NextResponse.json({ error: error.message }, { status: 500 })
  return NextResponse.json({ ok: true })
}

export async function DELETE(
  _request: Request,
  { params }: { params: Promise<{ id: string }> },
) {
  const { id } = await params
  let ctx
  try {
    ctx = await requireRole('agent')
  } catch (err) {
    return toErrorResponse(err)
  }

  const { error } = await supabaseAdmin()
    .from('quick_replies')
    .delete()
    .eq('id', id)
    .eq('account_id', ctx.accountId)
  if (error) return NextResponse.json({ error: error.message }, { status: 500 })
  return NextResponse.json({ ok: true })
}
