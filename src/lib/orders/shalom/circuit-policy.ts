import { errorKindOf, type Classified } from '@/lib/orders/shalom/classify'

export type CircuitMode = 'normal' | 'open' | 'recovery' | 'blocked'
export type CircuitReason = 'outage' | 'rate' | 'auth' | 'infrastructure' | null
export type CircuitOutcome = 'success' | 'neutral' | 'outage' | 'rate' | 'auth' | 'infrastructure'
export interface CircuitState {
  mode: CircuitMode
  failures: number
  level: number
  recoveryStage: number
  nextProbeAt: number | null
  reason: CircuitReason
}
const OUTAGE_SECONDS = [300, 600, 1200, 2400, 3600]
const RATE_SECONDS = [60, 120, 300, 600, 900]
const MAX_DATE = Date.parse('9999-12-31T23:59:59.999Z')
export const initialCircuit = (): CircuitState => ({ mode: 'normal', failures: 0, level: 0, recoveryStage: 0, nextProbeAt: null, reason: null })
export function outcomeForCircuit(c: Classified): CircuitOutcome {
  if (c.outcome === 'ok') return 'success'
  if (c.outcome === 'rate_limited') return 'rate'
  const kind = errorKindOf(c.outcome)
  if (kind === 'credentials') return 'auth'
  if (kind === 'integration' || c.outcome === 'unknown_state') return 'outage'
  return 'neutral'
}
export function circuitBudget(s: CircuitState, now: number, maxBatch: number): number {
  if (!Number.isSafeInteger(maxBatch) || maxBatch < 1 || s.mode === 'blocked') return 0
  if (s.mode === 'open') return s.nextProbeAt !== null && s.nextProbeAt <= now ? 1 : 0
  if (s.mode === 'recovery') return Math.min(maxBatch, [3, 5, 10][s.recoveryStage] ?? 1)
  return maxBatch
}
function open(s: CircuitState, reason: Exclude<CircuitReason, null>, now: number, retryAfterSeconds: number, authSeconds: number): CircuitState {
  const level = s.reason === reason ? Math.min(s.level + 1, 5) : 1
  const delay = Math.max(reason === 'rate' ? RATE_SECONDS[level - 1] : OUTAGE_SECONDS[level - 1], reason === 'auth' ? Math.max(3600, authSeconds) : 0, retryAfterSeconds)
  const deadline = Math.max(s.nextProbeAt ?? 0, now + delay * 1000)
  // An unrepresentable provider delay is never shortened: explicit operator intervention is required.
  if (!Number.isFinite(deadline) || deadline > MAX_DATE) return { ...s, mode: 'blocked', reason, level, recoveryStage: 0, nextProbeAt: null }
  return { ...s, mode: 'open', reason, level, recoveryStage: 0, nextProbeAt: deadline }
}
export function observeCircuit(s: CircuitState, outcome: CircuitOutcome, now: number, retryAfterSeconds: number | null = null, authSeconds = 3600): CircuitState {
  if (s.mode === 'blocked') return s
  const retry = typeof retryAfterSeconds === 'number' && retryAfterSeconds >= 0 ? Math.ceil(retryAfterSeconds) : 0
  if (outcome === 'success') return { ...s, failures: 0 }
  if (outcome === 'neutral') {
    // An order-specific answer does not prove recovery or a new provider failure.
    // Keep the single-probe limit, but retry at the next cron opportunity without escalating.
    if (s.mode === 'open') {
      const deadline = Math.max(s.nextProbeAt ?? 0, now + Math.max(60, retry) * 1000)
      if (!Number.isFinite(deadline) || deadline > MAX_DATE) return { ...s, mode: 'blocked', nextProbeAt: null }
      return { ...s, nextProbeAt: deadline }
    }
    if (s.mode === 'recovery') return s
    return { ...s, failures: 0 }
  }
  const next = { ...s, failures: Math.min(s.failures + 1, 3) }
  if (s.mode === 'normal' && outcome === 'outage' && next.failures < 3 && retry === 0) return next
  return open(next, outcome, now, retry, authSeconds)
}
// Call once per cron batch, only after durable application. Manual refresh never promotes recovery.
export function finishCircuitBatch(s: CircuitState, start: CircuitState, expected: number, attempted: number, successes: number, manual = false): CircuitState {
  if (manual || expected < 1 || attempted !== expected || successes !== attempted || s.failures !== 0) return s
  if (start.mode === 'open' && s.mode === 'open' && expected === 1) return { ...s, mode: 'recovery', nextProbeAt: null, recoveryStage: 0 }
  if (start.mode === 'recovery' && s.mode === 'recovery') return s.recoveryStage >= 2 ? initialCircuit() : { ...s, recoveryStage: s.recoveryStage + 1 }
  return s
}
