import type { SupabaseClient } from '@supabase/supabase-js'
import { normalizeAdReferral } from '@/lib/whatsapp/ad-referral'

/**
 * Gives the conversation to the seller of the campaign the ad belongs to. The database decides everything (see migration
 * 20270220000000). Best effort: it never throws and never blocks message processing.
 */
export async function assignCampaignSeller(
  db: SupabaseClient,
  args: { accountId: string; conversationId: string; referral: unknown },
): Promise<void> {
  const adId = normalizeAdReferral(args.referral)?.source_id
  if (!adId) return
  try {
    const { error } = await db.rpc('assign_conversation_from_campaign', {
      p_account: args.accountId,
      p_conversation: args.conversationId,
      p_ad_id: adId,
    })
    if (error) console.error('[campaign-seller] assignment failed:', error.code ?? 'no-code')
  } catch (error) {
    console.error('[campaign-seller] assignment failed:', error instanceof Error ? error.name : 'unknown')
  }
}

/** Second pass for leads whose ad was not in the catalog yet. Same contract: it never throws. */
export async function retryCampaignAssignments(db: SupabaseClient): Promise<number> {
  try {
    const { data, error } = await db.rpc('retry_campaign_assignments')
    if (error) {
      console.error('[campaign-seller] retry failed:', error.code ?? 'no-code')
      return 0
    }
    return typeof data === 'number' ? data : 0
  } catch (error) {
    console.error('[campaign-seller] retry failed:', error instanceof Error ? error.name : 'unknown')
    return 0
  }
}
