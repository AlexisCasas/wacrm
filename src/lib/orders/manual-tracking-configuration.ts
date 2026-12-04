import { fail, type ServiceResult } from '@/lib/orders/logistics/documents'

export type ManualTrackingConfiguration =
  | { trackingMode: 'shalom'; agencyName: null }
  | { trackingMode: 'manual'; agencyName: string }

// Reject unexpected values. Only a verified operator can invoke the database RPC;
// client-supplied account, user and roles are never used.
export function parseTrackingConfiguration(body: Record<string, unknown> | null): ServiceResult<ManualTrackingConfiguration> {
  if (!body || typeof body.tracking_mode !== 'string') return fail(400, 'invalid_tracking_mode')
  if (body.tracking_mode === 'shalom') {
    if (body.manual_agency_name !== undefined && body.manual_agency_name !== null) return fail(400, 'agency_not_allowed_for_shalom')
    return { ok: true, status: 200, body: { trackingMode: 'shalom', agencyName: null } }
  }
  if (body.tracking_mode !== 'manual') return fail(400, 'invalid_tracking_mode')
  if (typeof body.manual_agency_name !== 'string') return fail(400, 'invalid_agency')
  const agencyName = body.manual_agency_name.trim()
  if (!agencyName || agencyName.length > 120 || /[\u0000-\u001f\u007f-\u009f]/u.test(agencyName)) return fail(400, 'invalid_agency')
  return { ok: true, status: 200, body: { trackingMode: 'manual', agencyName } }
}

/**
 * The write route is intentionally disabled by default, even after code/migrations
 * are deployed. Enable only after the manual packing, outbound messaging and
 * regression gates pass together; NOT during the intermediate increments.
 */
export function isManualTrackingWriteEnabled(): boolean {
  return process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED === 'true'
}
