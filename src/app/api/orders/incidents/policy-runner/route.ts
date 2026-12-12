import { timingSafeEqual } from 'node:crypto'
import { NextResponse } from 'next/server'

import { supabaseAdmin } from '@/lib/flows/admin-client'
import { policyRunnerServerEnabled, runPolicyRunner } from '@/lib/orders/incidents/policy-runner'

// One tick of the policy-rules runner. Same secret convention as the other crons, but NOTHING schedules it, and without
// LOGISTICS_POLICY_RUNNER_ENABLED=true it does not even open a database client. The answer carries counts only.
export async function GET(request: Request) {
  const expected = process.env.AUTOMATION_CRON_SECRET
  if (!expected) return NextResponse.json({ error: 'cron not configured' }, { status: 503 })
  const supplied = Buffer.from(request.headers.get('x-cron-secret') ?? '')
  const wanted = Buffer.from(expected)
  if (supplied.length !== wanted.length || !timingSafeEqual(supplied, wanted)) {
    return NextResponse.json({ error: 'Unauthorized' }, { status: 401 })
  }
  if (!policyRunnerServerEnabled()) return NextResponse.json({ enabled: false })
  try {
    return NextResponse.json({ enabled: true, ...(await runPolicyRunner(supabaseAdmin())) })
  } catch (error) {
    console.error('[policy-runner] tick failed:', error instanceof Error ? error.message : 'unknown')
    return NextResponse.json({ error: 'runner failed' }, { status: 500 })
  }
}
