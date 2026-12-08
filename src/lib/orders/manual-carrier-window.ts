/** Conservative Olva-only check for a normal WhatsApp media message.
 * The customer's latest inbound timestamp must be within 23h55m.
 * The 5-minute margin avoids the expiry race during Meta processing.
 * No template, no paid-message fallback and no writes are performed here.
 */
export function manualReceiptWindowIsOpen(lastInbound: string | null, nowMs: number): boolean {
  if (!lastInbound || !Number.isFinite(nowMs)) return false
  const timestamp = Date.parse(lastInbound)
  if (!Number.isFinite(timestamp)) return false
  const ageMs = nowMs - timestamp
  return ageMs >= 0 && ageMs < (24 * 60 - 5) * 60_000
}
