/**
 * Distinguish a legitimately absent optional mode row (Shalom default)
 * from an inconsistent row returned by the database.
 * Do NOT rewrite Shalom behavior; call this only in the new read-only
 * manual-carrier mode API before resolving the optional configuration.
 */
export function isValidTrackingModeRecord(
  row: { tracking_mode?: unknown; manual_agency_name?: unknown } | null | undefined,
): boolean {
  if (row == null) return true
  if (row.tracking_mode === 'shalom') return row.manual_agency_name === null
  if (row.tracking_mode !== 'manual' || typeof row.manual_agency_name !== 'string') return false
  const agency = row.manual_agency_name
  return agency.trim().length > 0 &&
    agency.length <= 120 &&
    !/[\u0000-\u001f\u007f-\u009f]/u.test(agency)
}
