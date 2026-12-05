import type { ConfirmedOrder } from '@/lib/orders/confirmed-orders-types'

export type AgencyPresentation =
  | { kind: 'shalom'; agency: string }
  | { kind: 'manual'; tracking: string; commercial: string | null }
  | { kind: 'unknown' }

/**
 * What "Pedidos confirmados" shows as the agency of an order. Pure and read-only.
 * - Shalom tracking (or no tracking row): today's presentation, the commercial agency, unchanged.
 * - Manual tracking: the effective logistics agency is primary; the commercial agency is secondary only when it is different.
 * - Tracking not known (lookup failed / not loaded): `unknown`, so a possibly wrong agency is never shown.
 */
export function agencyPresentation(order: Pick<ConfirmedOrder, 'agency' | 'tracking'>): AgencyPresentation {
  const t = order.tracking
  if (!t) return { kind: 'unknown' }
  if (t.mode === 'shalom') return { kind: 'shalom', agency: order.agency }
  const commercial = (order.agency ?? '').trim()
  const same = commercial.toLowerCase() === t.name.trim().toLowerCase()
  return { kind: 'manual', tracking: t.name, commercial: commercial && !same ? commercial : null }
}
