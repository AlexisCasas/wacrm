import { timingSafeEqual } from 'node:crypto'
import { NextResponse } from 'next/server'

import { supabaseAdmin } from '@/lib/flows/admin-client'
import { pickupNoticeRunnerServerEnabled, runPickupNoticeRunner } from '@/lib/orders/pickup-notices/runner'

// One tick of the pickup reminders. Same secret convention as the other crons, but NOTHING schedules it, and without
// F3_PICKUP_NOTICES_RUNNER_ENABLED=true it does not even open a database client. Sending needs F3_PICKUP_NOTICES_SEND_ENABLED=true too.
// The answer carries counts only.
export async function GET(request: Request) {
  const expected = process.env.AUTOMATION_CRON_SECRET
  if (!expected) return NextResponse.json({ error: 'cron not configured' }, { status: 503 })
  const supplied = Buffer.from(request.headers.get('x-cron-secret') ?? '')
  const wanted = Buffer.from(expected)
  if (supplied.length !== wanted.length || !timingSafeEqual(supplied, wanted)) {
    return NextResponse.json({ error: 'Unauthorized' }, { status: 401 })
  }
  if (!pickupNoticeRunnerServerEnabled()) return NextResponse.json({ enabled: false })
  try {
    return NextResponse.json({ enabled: true, ...(await runPickupNoticeRunner(supabaseAdmin())) })
  } catch (error) {
    console.error('[pickup-notices] tick failed:', error instanceof Error ? error.message : 'unknown')
    return NextResponse.json({ error: 'runner failed' }, { status: 500 })
  }
}
