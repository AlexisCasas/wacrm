import type { SupabaseClient } from '@supabase/supabase-js'

/** Meta can report `failed` before the sent message is saved, so the status update finds no row. The packaging notice keeps the fact by wamid and
 * reconciles it later (20270221000000). Returns false when it could not be stored and the webhook delivery should be retried. */
export async function recordPackagingDeliveryFailure(db: SupabaseClient, accountId: string, wamid: string, code: number | null = null): Promise<boolean> {
  try {
    const res = await db.rpc('record_packaging_delivery_failure', { p_account: accountId, p_wamid: wamid, p_code: code })
    // Function not there (app ahead of the migration): nothing to retry for.
    if (!res?.error || res.error.code === 'PGRST202' || res.error.code === '42883') return true
    console.error('[webhook] packaging failure not recorded', { code: res.error.code ?? 'unknown' })
  } catch {
    console.error('[webhook] packaging failure not recorded', { code: 'exception' })
  }
  return false
}
