// Keeps the screen's lists equal to the database, and the migration inert: nothing it does by being applied.
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it, vi } from 'vitest'

import { historyRunnerServerEnabled, runHistoryFollowUp } from './history-runner'
import { INCIDENT_WORK_STATES } from './inbox-types'

const sql = readFileSync(join(process.cwd(), 'supabase/migrations/20270120000000_logistics_history_audit.sql'), 'utf8')

describe('historical audit migration', () => {
  it('derives exactly the working states the screen knows', () => {
    for (const state of INCIDENT_WORK_STATES) expect(sql).toContain(`'${state}'`)
  })

  it('is additive: it alters no existing object and switches nothing on', () => {
    const code = sql.replace(/--.*$/gm, '')
    expect(code).not.toMatch(/ALTER TABLE public\.(?!logistics_history_|logistics_incident_dispositions)/)
    expect(code).not.toMatch(/DROP (TABLE|FUNCTION|COLUMN|VIEW)/i)
    expect(code).not.toMatch(/INSERT INTO public\.(logistics_history_settings|logistics_incident_settings|logistics_incident_rules)/)
    expect(code).not.toMatch(/(UPDATE|DELETE FROM) public\.(order_|shalom_|messages|conversations|logistics_incident_settings)/)
    expect(code).toContain('follow_up_enabled BOOLEAN NOT NULL DEFAULT FALSE')
  })
})

describe('follow-up runner', () => {
  it('is off unless the server variable says exactly true', () => {
    expect(historyRunnerServerEnabled({})).toBe(false)
    expect(historyRunnerServerEnabled({ LOGISTICS_HISTORY_RUNNER_ENABLED: '1' })).toBe(false)
    expect(historyRunnerServerEnabled({ LOGISTICS_HISTORY_RUNNER_ENABLED: 'true' })).toBe(true)
  })

  it('one failing account does not stop the others', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {})
    const accounts = [{ account_id: 'a' }, { account_id: 'b' }]
    const query = { select: () => query, eq: () => query, order: () => query, limit: async () => ({ data: accounts, error: null }) }
    const admin = {
      from: () => query,
      rpc: (_: string, args: { p_account: string }) => ({
        abortSignal: async () => (args.p_account === 'a' ? { data: null, error: { code: '57014' } } : { data: { ok: true, created: 3 }, error: null }),
      }),
    }
    await expect(runHistoryFollowUp(admin as never)).resolves.toEqual({ accounts: 2, ran: 1, skipped: 0, failed: 1, created: 3 })
  })
})
