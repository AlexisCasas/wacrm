// Follow-up of NEW problems on orders older than the account's detect_from (the live detectors never open those).
// OFF BY DEFAULT twice: the server variable and the account row. No schedule calls it: whoever operates WACRM has to add one on purpose.
// One database transaction per account; the database prevents overlaps, caps the batch, spaces the runs and records failures.
import type { SupabaseClient } from '@supabase/supabase-js'

const ENABLED_VARIABLE = 'LOGISTICS_HISTORY_RUNNER_ENABLED'
export const historyRunnerServerEnabled = (env: Record<string, string | undefined> = process.env) => env[ENABLED_VARIABLE] === 'true'

export const HISTORY_RUNNER_MAX_ACCOUNTS = 10
export const HISTORY_RUNNER_CALL_TIMEOUT_MS = 25_000

export interface HistoryRunnerSummary {
  accounts: number
  ran: number
  skipped: number
  failed: number
  created: number
}

export async function runHistoryFollowUp(admin: SupabaseClient): Promise<HistoryRunnerSummary> {
  const enabled = await admin
    .from('logistics_history_settings')
    .select('account_id')
    .eq('follow_up_enabled', true)
    .order('last_run_at', { ascending: true, nullsFirst: true })
    .limit(HISTORY_RUNNER_MAX_ACCOUNTS)
  if (enabled.error) throw new Error(`accounts_failed:${enabled.error.code}`)
  const accounts = (enabled.data ?? []) as Array<{ account_id: string }>
  const summary: HistoryRunnerSummary = { accounts: accounts.length, ran: 0, skipped: 0, failed: 0, created: 0 }

  for (const { account_id } of accounts) {
    // one account failing never stops the others
    try {
      const { data, error } = await admin
        .rpc('run_logistics_history_followup', { p_account: account_id })
        .abortSignal(AbortSignal.timeout(HISTORY_RUNNER_CALL_TIMEOUT_MS))
      if (error) throw new Error(error.code)
      const result = data as { ok: boolean; reason?: string; created?: number }
      if (result.ok) {
        summary.ran += 1
        summary.created += result.created ?? 0
      } else if (result.reason === 'failed') summary.failed += 1
      else summary.skipped += 1
    } catch (error) {
      summary.failed += 1
      console.error('[history-runner] run failed:', error instanceof Error ? error.message : 'unknown')
    }
  }
  return summary
}
