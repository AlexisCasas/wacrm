// Pure rules shared by the Supervisor resolution routes and panel (no server imports).

export const RESOLUTION_REASON_MIN = 10
export const RESOLUTION_REASON_MAX = 500

/** The trimmed reason, or null when it is missing, too short/long or has control characters. */
export function validResolutionReason(value: unknown): string | null {
  if (typeof value !== 'string') return null
  const reason = value.trim()
  if (reason.length < RESOLUTION_REASON_MIN || reason.length > RESOLUTION_REASON_MAX) return null
  if (/[\u0000-\u001f\u007f-\u009f]/u.test(reason)) return null
  return reason
}
