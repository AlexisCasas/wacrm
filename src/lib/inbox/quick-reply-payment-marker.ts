import type { SupabaseClient } from '@supabase/supabase-js'

import { isUuid } from '@/lib/orders/logistics/files'
import { paymentPendingExpiry } from '@/lib/inbox/payment-pending'

// POST-FIX-02. A worker who sends, unedited, a quick reply that the owner marked as "payment methods"
// gets the same 24 h "Pago pendiente" marker the Flow engine writes (commercial_payment_pending).
// Called ONLY after the WhatsApp send was confirmed. It never throws: a failed marker write is logged
// and the send stays a success (same rule as engine.ts after a confirmed send).

export type PaymentMarkerOutcome = 'marked' | 'skipped' | 'failed'

export async function markPaymentPendingForQuickReply(
  admin: SupabaseClient,
  input: {
    accountId: string; conversationId: string; quickReplyId: unknown
    messageType: string; sentText: unknown; now?: Date
  },
): Promise<PaymentMarkerOutcome> {
  try {
    if (input.messageType !== 'text' || typeof input.sentText !== 'string') return 'skipped'
    if (typeof input.quickReplyId !== 'string' || !isUuid(input.quickReplyId)) return 'skipped'
    const { data, error } = await admin.from('quick_replies')
      .select('id, kind, content_text, mark_payment_pending')
      .eq('id', input.quickReplyId).eq('account_id', input.accountId).maybeSingle()
    if (error) { console.error('[quick-reply-marker] lookup failed:', error.message); return 'failed' }
    if (!data || data.mark_payment_pending !== true || data.kind !== 'text') return 'skipped'
    if (typeof data.content_text !== 'string' || data.content_text.trim() !== input.sentText.trim()) return 'skipped'
    const sentAt = input.now ?? new Date()
    const { error: writeError } = await admin.from('commercial_payment_pending').upsert({
      account_id: input.accountId,
      conversation_id: input.conversationId,
      sent_at: sentAt.toISOString(),
      expires_at: paymentPendingExpiry(sentAt).toISOString(),
    }, { onConflict: 'account_id,conversation_id' })
    if (writeError) { console.error('[quick-reply-marker] marker write failed:', writeError.message); return 'failed' }
    return 'marked'
  } catch (err) {
    console.error('[quick-reply-marker] unexpected failure:', err instanceof Error ? err.message : 'unknown')
    return 'failed'
  }
}

/** Who may turn the flag on/off: account owner/admin or an operational supervisor of the SAME account. */
export async function canConfigurePaymentMarker(
  admin: SupabaseClient, ctx: { accountId: string; userId: string; role: string },
): Promise<boolean> {
  if (ctx.role === 'owner' || ctx.role === 'admin') return true
  const { data } = await admin.from('profiles').select('operational_role')
    .eq('user_id', ctx.userId).eq('account_id', ctx.accountId).maybeSingle()
  return data?.operational_role === 'supervisor'
}
