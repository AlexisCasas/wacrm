import type { SupabaseClient } from '@supabase/supabase-js'

/** The customer's latest message in any chat of this contact (the account has one WhatsApp number). Throws if unreadable. */
export async function readLastInbound(db: SupabaseClient, accountId: string, contactId: string): Promise<string | null> {
  const chats = await db.from('conversations').select('id').eq('account_id', accountId).eq('contact_id', contactId)
  if (chats.error) throw new Error('window_unreadable')
  const ids = (chats.data ?? []).map((c: { id: string }) => c.id)
  if (ids.length === 0) return null
  const last = await db.from('messages').select('created_at').in('conversation_id', ids).eq('sender_type', 'customer')
    .order('created_at', { ascending: false }).limit(1)
  if (last.error) throw new Error('window_unreadable')
  return (last.data?.[0] as { created_at: string } | undefined)?.created_at ?? null
}
