import type { SupabaseClient } from '@supabase/supabase-js';

import { ContactTagWriteError } from '@/lib/contacts/tag-write';

/**
 * Extra authorization for the Logistics operational role on the
 * contact-tag endpoints.
 *
 * `contact_tags` / `contacts` RLS is account-wide (agent+), so on its own it
 * would let a Logistics member tag ANY contact of the account, including chats
 * that are still in the Commercial stage. Conversation visibility, by contrast,
 * is already stage-aware through RLS (conversation handoff migration). So for
 * `operational_role = 'logistics'` we require that the caller can SEE at least
 * one conversation of the contact, reading with the caller's own RLS-scoped
 * client (never service_role).
 *
 * Every other role (Commercial, Supervisor, legacy/null) is deliberately left
 * untouched: this function returns without any query for them.
 */
export async function assertLogisticsCanManageContactTags(
  db: SupabaseClient,
  input: { userId: string; accountId: string; contactId: string }
): Promise<void> {
  const profile = await db
    .from('profiles')
    .select('operational_role')
    .eq('user_id', input.userId)
    .eq('account_id', input.accountId)
    .maybeSingle();

  if (profile.error) {
    throw new ContactTagWriteError('Could not verify operational role', 500);
  }
  if (profile.data?.operational_role !== 'logistics') return;

  const conversation = await db
    .from('conversations')
    .select('id')
    .eq('account_id', input.accountId)
    .eq('contact_id', input.contactId)
    .limit(1)
    .maybeSingle();

  if (conversation.error) {
    throw new ContactTagWriteError('Could not verify conversation access', 500);
  }
  if (!conversation.data) {
    throw new ContactTagWriteError('Contact not found', 404);
  }

  // A live incoming call makes a chat readable without making it this area's to work.
  const access = await db.rpc('conversation_operational_access', {
    p_account_id: input.accountId,
    p_conversation_id: conversation.data.id,
  });
  if (access.error) {
    throw new ContactTagWriteError('Could not verify conversation access', 500);
  }
  if (access.data !== true) {
    throw new ContactTagWriteError('Contact not found', 404);
  }
}
