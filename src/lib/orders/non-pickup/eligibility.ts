// F3-NR-01 · Pure/read-only projector for Logistics' shared non-pickup filter.
// It does NOT read/write DB, alter Shalom or schedule any notifications.
// The caller must supply a reliably captured arrival day and verified shipment
// state from the same account / current guide. Never infer an arrival from
// order confirmation, creation time or first WACRM observation.
export type ArrivalBasis = 'calendar_date' | 'zoned_timestamp' | 'local_timestamp' | 'first_observation' | 'unrecognized' | null
export type NonPickupBucket = 'not_due' | 'review_offer' | 'abandonment_review' | 'requires_review' | 'not_applicable'

export interface NonPickupProjectionInput {
  readonly arrivalDayLima: string | null
  readonly dateBasis: ArrivalBasis
  readonly now: Date
  readonly atDestination: boolean
  readonly pickedUp: boolean
  readonly cancelled: boolean
  readonly finalized: boolean
  readonly guideAmbiguous: boolean
  readonly managementStatus?: 'in_review' | 'offered' | 'referred' | 'in_return' | 'returned' | 'resolved' | null
}

export interface NonPickupProjection {
  readonly bucket: NonPickupBucket
  readonly daysSinceArrival: number | null
  readonly active: boolean
}

function strictDay(day: string): number | null {
  if (!/^\d{4}-\d{2}-\d{2}$/.test(day)) return null
  const year = Number(day.slice(0, 4))
  const month = Number(day.slice(5, 7))
  const date = Number(day.slice(8, 10))
  const utc = Date.UTC(year, month - 1, date)
  const parsed = new Date(utc)
  if (year < 2000 || parsed.getUTCFullYear() !== year || parsed.getUTCMonth() + 1 !== month || parsed.getUTCDate() !== date) return null
  return utc
}

function dayInLima(now: Date): number | null {
  if (!Number.isFinite(now.getTime())) return null
  const parts = new Intl.DateTimeFormat('en-US', {
    timeZone: 'America/Lima', year: 'numeric', month: '2-digit', day: '2-digit',
  }).formatToParts(now)
  const get = (type: 'year' | 'month' | 'day') => parts.find(x => x.type === type)?.value ?? ''
  return strictDay(`${get('year')}-${get('month')}-${get('day')}`)
}

export function projectNonPickup(input: NonPickupProjectionInput): NonPickupProjection {
  const inactive = input.managementStatus === 'resolved'
  if (input.pickedUp || input.cancelled || input.finalized || !input.atDestination) {
    return { bucket: 'not_applicable', daysSinceArrival: null, active: false }
  }
  if (input.guideAmbiguous || (input.dateBasis !== 'calendar_date' && input.dateBasis !== 'zoned_timestamp' && input.dateBasis !== 'local_timestamp')) {
    return { bucket: 'requires_review', daysSinceArrival: null, active: false }
  }
  const start = input.arrivalDayLima ? strictDay(input.arrivalDayLima) : null
  const current = dayInLima(input.now)
  if (start === null || current === null || current < start) {
    return { bucket: 'requires_review', daysSinceArrival: null, active: false }
  }
  const daysSinceArrival = Math.round((current - start) / 86_400_000)
  const bucket: NonPickupBucket = daysSinceArrival >= 30 ? 'abandonment_review' : daysSinceArrival >= 20 ? 'review_offer' : 'not_due'
  return { bucket, daysSinceArrival, active: !inactive && daysSinceArrival >= 20 }
}
