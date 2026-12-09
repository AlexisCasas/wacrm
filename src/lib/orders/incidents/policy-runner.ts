// The periodic runner of the policy rules (Fase 3 · F3-01B). OFF BY DEFAULT three times over: the server variable, the account's runner
// row and each rule. No schedule calls it: whoever operates WACRM has to add one on purpose.
// One database transaction per rule and account; the database prevents overlaps, records failures and delays the retries.
import type { SupabaseClient } from '@supabase/supabase-js'

const ENABLED_VARIABLE = 'LOGISTICS_POLICY_RUNNER_ENABLED'
export const policyRunnerServerEnabled = (env: Record<string, string | undefined> = process.env) => env[ENABLED_VARIABLE] === 'true'

export const POLICY_RUNNER_MAX_RUNS = 20
export const POLICY_RUNNER_BUDGET_MS = 40_000
export const POLICY_RUNNER_CALL_TIMEOUT_MS = 25_000

export interface PolicyRunnerSummary {
  due: number
  ran: number
  skipped: number
  failed: number
  deferred: number
  created: number
  reopened: number
  linked: number
  cleared: number
}

type RunResult = { ok: boolean; reason?: string; created?: number; reopened?: number; linked?: number; cleared?: number }

export async function runPolicyRunner(
  admin: SupabaseClient,
  options: { maxRuns?: number; budgetMs?: number; clock?: () => number } = {},
): Promise<PolicyRunnerSummary> {
  const clock = options.clock ?? Date.now
  const deadline = clock() + (options.budgetMs ?? POLICY_RUNNER_BUDGET_MS)
  const summary: PolicyRunnerSummary = { due: 0, ran: 0, skipped: 0, failed: 0, deferred: 0, created: 0, reopened: 0, linked: 0, cleared: 0 }

  const due = await admin.rpc('logistics_policy_due_runs', { p_limit: options.maxRuns ?? POLICY_RUNNER_MAX_RUNS })
  if (due.error) throw new Error(`due_runs_failed:${due.error.code}`)
  const pairs = (due.data ?? []) as Array<{ account_id: string; type_code: string }>
  summary.due = pairs.length

  for (const [index, pair] of pairs.entries()) {
    if (clock() >= deadline) {
      summary.deferred = pairs.length - index
      break
    }
    // one account or rule failing never stops the others
    try {
      const { data, error } = await admin
        .rpc('run_logistics_policy_rule_scheduled', { p_account: pair.account_id, p_type: pair.type_code })
        .abortSignal(AbortSignal.timeout(POLICY_RUNNER_CALL_TIMEOUT_MS))
      if (error) throw new Error(error.code)
      const result = data as RunResult
      if (result.ok) {
        summary.ran += 1
        summary.created += result.created ?? 0
        summary.reopened += result.reopened ?? 0
        summary.linked += result.linked ?? 0
        summary.cleared += result.cleared ?? 0
      } else if (result.reason === 'failed') summary.failed += 1
      else summary.skipped += 1
    } catch (error) {
      summary.failed += 1
      console.error('[policy-runner] run failed:', pair.type_code, error instanceof Error ? error.message : 'unknown')
    }
  }
  return summary
}
