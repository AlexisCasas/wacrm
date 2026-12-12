/**
 * Pure display/interaction gate for the isolated Otras agencias UI.
 *
 * A missing optional mode row is resolved by the backend to `shalom`.
 * An unavailable, malformed or unauthorized response is NEVER equivalent
 * to that valid Shalom default: keep actions disabled until revalidated.
 */
export type TrackingModePayload = {
  tracking_mode?: unknown
  manual_agency_name?: unknown
} | null | undefined

export type CarrierUiGate =
  | { kind: 'shalom'; agencyName: null }
  | { kind: 'manual'; agencyName: string }
  | { kind: 'blocked'; agencyName: null }

export function resolveCarrierUiGate(
  httpOk: boolean,
  payload: TrackingModePayload,
): CarrierUiGate {
  if (!httpOk || !payload) return { kind: 'blocked', agencyName: null }
  if (payload.tracking_mode === 'shalom' &&
      (payload.manual_agency_name === null || payload.manual_agency_name === undefined)) {
    return { kind: 'shalom', agencyName: null }
  }
  if (payload.tracking_mode === 'manual' &&
      typeof payload.manual_agency_name === 'string') {
    const agencyName = payload.manual_agency_name.trim()
    if (agencyName.length > 0 && agencyName.length <= 120 &&
        !/[\u0000-\u001f\u007f-\u009f]/u.test(agencyName)) {
      return { kind: 'manual', agencyName }
    }
  }
  return { kind: 'blocked', agencyName: null }
}
