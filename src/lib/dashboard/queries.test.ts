import type { SupabaseClient } from '@supabase/supabase-js'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'

import { daysAgoStart } from './date-utils'
import { loadConversationsSeries, loadResponseTime } from './queries'

const fakeDb = (data: unknown, error: unknown = null) => {
  const rpc = vi.fn().mockResolvedValue({ data, error })
  return { db: { rpc } as unknown as SupabaseClient, rpc }
}

describe('dashboard message charts', () => {
  beforeEach(() => {
    // A Wednesday, at local noon.
    vi.useFakeTimers()
    vi.setSystemTime(new Date(2030, 2, 13, 12, 0))
  })
  afterEach(() => {
    vi.useRealTimers()
  })

  it('asks the database for the series and fills the days without messages', async () => {
    const { db, rpc } = fakeDb([{ day: '2030-03-12', incoming: 4000, outgoing: 9000 }])

    await expect(loadConversationsSeries(db, 3)).resolves.toEqual([
      { day: '2030-03-11', incoming: 0, outgoing: 0 },
      { day: '2030-03-12', incoming: 4000, outgoing: 9000 },
      { day: '2030-03-13', incoming: 0, outgoing: 0 },
    ])
    expect(rpc).toHaveBeenCalledWith('dashboard_message_series', {
      p_since: daysAgoStart(2).toISOString(),
      p_timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    })
  })

  it('weights the response averages by samples, per weekday and per week', async () => {
    const { db, rpc } = fakeDb([
      { day: '2030-03-04', total_minutes: 30, samples: 3 }, // Monday, last week
      { day: '2030-03-10', total_minutes: 50, samples: 1 }, // Sunday, last week
      { day: '2030-03-11', total_minutes: 90, samples: 1 }, // Monday, this week
    ])

    const summary = await loadResponseTime(db)

    expect(rpc).toHaveBeenCalledWith('dashboard_response_time', {
      p_since: daysAgoStart(13).toISOString(),
      p_timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    })
    expect(summary.buckets[0]).toEqual({ dow: 0, avgMinutes: 30, samples: 4 })
    expect(summary.buckets[6]).toEqual({ dow: 6, avgMinutes: 50, samples: 1 })
    expect(summary.buckets[1]).toEqual({ dow: 1, avgMinutes: null, samples: 0 })
    expect(summary.thisWeekAvg).toBe(90)
    expect(summary.lastWeekAvg).toBe(20)
  })

  it('surfaces database errors instead of drawing an empty chart', async () => {
    const { db } = fakeDb(null, new Error('canceled'))

    await expect(loadConversationsSeries(db, 7)).rejects.toThrow('canceled')
    await expect(loadResponseTime(db)).rejects.toThrow('canceled')
  })
})
