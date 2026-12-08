// Fase 3 · F3-02B: one tick for every account that switched the pickup reminders on: advisor notices (in-app), preparation of the customer
// reminders and, only if the send variable is also on, dispatch. OFF BY DEFAULT and NOTHING SCHEDULES IT.
import type { SupabaseClient } from '@supabase/supabase-js'

import { dispatchPickupNotices, emptyDispatch, type DispatchDeps, type DispatchSummary } from './dispatcher'

const ENABLED_VARIABLE = 'F3_PICKUP_NOTICES_RUNNER_ENABLED'
export const pickupNoticeRunnerServerEnabled = (env: Record<string, string | undefined> = process.env) => env[ENABLED_VARIABLE] === 'true'

export const NOTICE_RUNNER_MAX_ACCOUNTS = 20
export const NOTICE_RUNNER_BUDGET_MS = 40_000

export interface NoticeRunnerSummary extends DispatchSummary {
  accounts: number
  prepared: number
  advisor: number
  failedAccounts: number
  deferred: number
}

export async function runPickupNoticeRunner(admin: SupabaseClient, options: DispatchDeps & { clock?: () => number } = {}): Promise<NoticeRunnerSummary> {
  const clock = options.clock ?? Date.now
  const deadline = clock() + NOTICE_RUNNER_BUDGET_MS
  const summary: NoticeRunnerSummary = { ...emptyDispatch(), accounts: 0, prepared: 0, advisor: 0, failedAccounts: 0, deferred: 0 }

  const [customer, advisor] = await Promise.all([
    admin.from('shalom_pickup_notice_settings').select('account_id').eq('enabled', true).order('account_id').limit(NOTICE_RUNNER_MAX_ACCOUNTS),
    admin.from('shalom_pickup_advisor_settings').select('account_id').eq('enabled', true).order('account_id').limit(NOTICE_RUNNER_MAX_ACCOUNTS),
  ])
  if (customer.error || advisor.error) throw new Error(`settings_failed:${(customer.error ?? advisor.error)!.code}`)
  const customerIds = new Set((customer.data ?? []).map((r) => (r as { account_id: string }).account_id))
  const advisorIds = new Set((advisor.data ?? []).map((r) => (r as { account_id: string }).account_id))
  const accounts = [...new Set([...customerIds, ...advisorIds])]
  summary.accounts = accounts.length

  for (const [index, accountId] of accounts.entries()) {
    if (clock() >= deadline) {
      summary.deferred = accounts.length - index
      break
    }
    // one account failing never stops the others
    try {
      if (advisorIds.has(accountId)) {
        const run = await admin.rpc('run_shalom_pickup_advisor_notices', { p_account: accountId })
        if (run.error) throw new Error(run.error.code)
        summary.advisor += (run.data as { sent?: number }).sent ?? 0
      }
      if (customerIds.has(accountId)) {
        const run = await admin.rpc('prepare_shalom_pickup_notices', { p_account: accountId, p_actor: null })
        if (run.error) throw new Error(run.error.code)
        summary.prepared += (run.data as { created?: number }).created ?? 0
        const sent = await dispatchPickupNotices(admin, accountId, options)
        for (const key of Object.keys(sent) as Array<keyof DispatchSummary>) summary[key] += sent[key]
      }
    } catch (error) {
      summary.failedAccounts += 1
      console.error('[pickup-notices] account failed:', error instanceof Error ? error.message : 'unknown')
    }
  }
  return summary
}
