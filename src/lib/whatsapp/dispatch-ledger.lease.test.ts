import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { LEDGER_HEARTBEAT_MAX, LEDGER_HEARTBEAT_MS, ledgerRun, type LedgerClaim } from './dispatch-ledger'

// The database side (claim, expiry, takeover, old token) is proven against the real functions in supabase/ci/flow-pass-lease-test.sql.
// Here: the client renews the claim while a step runs, and stops.

const claim: LedgerClaim = { outcome: 'claimed', token: 't1', steps: { flows: 'pending', automations: 'pending', ai: 'pending', webhook: 'pending' }, isFirstInbound: false, contactCreated: false, flowConsumed: null, attempts: 1 }
let calls: string[] = []
const db = (answer: () => boolean = () => true) => ({
  rpc: vi.fn(async (_fn: string, args: { p_status: string }) => { calls.push(args.p_status); return { data: answer(), error: null } }),
}) as never
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms))

beforeEach(() => { calls = []; vi.useFakeTimers() })
afterEach(() => { vi.useRealTimers() })

describe('claim renewal during a long step', () => {
  it('renews every minute while the step runs and stops when it ends', async () => {
    const done = ledgerRun(db(), 'a', 'w', claim, 'c').step('flows', () => sleep(250_000))
    await vi.advanceTimersByTimeAsync(250_000)
    await done
    expect(calls).toEqual(['started', 'started', 'started', 'started', 'started', 'done'])
    await vi.advanceTimersByTimeAsync(600_000)
    expect(calls).toHaveLength(6)
  })
  it('gives up after a bounded number of renewals, so a hung step still expires', async () => {
    void ledgerRun(db(), 'a', 'w', claim, 'c').step('flows', () => new Promise<void>(() => {}))
    await vi.advanceTimersByTimeAsync(LEDGER_HEARTBEAT_MS * (LEDGER_HEARTBEAT_MAX + 10))
    expect(calls).toHaveLength(1 + LEDGER_HEARTBEAT_MAX)
  })
  it('a failed renewal does not interrupt the step, and a failing step stops renewing', async () => {
    let n = 0
    const done = ledgerRun(db(() => ++n !== 2), 'a', 'w', claim, 'c').step('flows', async () => { await sleep(70_000); throw new Error('boom') })
    const outcome = expect(done).rejects.toThrow('boom')
    await vi.advanceTimersByTimeAsync(70_000)
    await outcome
    await vi.advanceTimersByTimeAsync(600_000)
    expect(calls).toEqual(['started', 'started'])
  })
})
