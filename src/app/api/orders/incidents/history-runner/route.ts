import { timingSafeEqual } from 'node:crypto'
import { NextResponse } from 'next/server'

import { supabaseAdmin } from '@/lib/flows/admin-client'
import { historyRunnerServerEnabled, runHistoryFollowUp } from '@/lib/orders/incidents/history-runner'

// One tick of the historical follow-up. Same secret convention as the other crons, but NOTHING schedules it, and without
// LOGISTICS_HISTORY_RUNNER_ENABLED=true it does not even open a database client. The answer carries counts only.
export async function GET(request: Request) {
  const expected = process.env.AUTOMATION_CRON_SECRET
  if (!expected) return NextResponse.json({ error: 'cron not configured' }, { status: 503 })
  const supplied = Buffer.from(request.headers.get('x-cron-secret') ?? '')
  const wanted = Buffer.from(expected)
  if (supplied.length !== wanted.length || !timingSafeEqual(supplied, wanted)) {
    return NextResponse.json({ error: 'Unauthorized' }, { status: 401 })
  }
  if (!historyRunnerServerEnabled()) return NextResponse.json({ enabled: false })
  try {
    return NextResponse.json({ enabled: true, ...(await runHistoryFollowUp(supabaseAdmin())) })
  } catch (error) {
    console.error('[history-runner] tick failed:', error instanceof Error ? error.message : 'unknown')
    return NextResponse.json({ error: 'runner failed' }, { status: 500 })
  }
}
