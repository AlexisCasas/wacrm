// Optional tracking modality of an order. This module does not trigger a carrier integration.
// IMPORTANT: missing configuration preserves the existing Shalom flow.
export type OrderTrackingMode = 'shalom' | 'manual'

export interface TrackingModeView {
  tracking_mode: OrderTrackingMode
  manual_agency_name: string | null
}

export function resolveTrackingMode(
  row: { tracking_mode?: unknown; manual_agency_name?: unknown } | null | undefined,
): TrackingModeView {
  if (row?.tracking_mode === 'manual' &&
      typeof row.manual_agency_name === 'string' &&
      row.manual_agency_name.trim().length > 0) {
    return { tracking_mode: 'manual', manual_agency_name: row.manual_agency_name }
  }
  return { tracking_mode: 'shalom', manual_agency_name: null }
}
