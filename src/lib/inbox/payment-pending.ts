/** Temporary commercial badge, independent of order states and manually assigned tags. */
export const COMMERCIAL_PAYMENT_PENDING_MS = 24 * 60 * 60 * 1000;
export function paymentPendingExpiry(sentAt: Date): Date {
  return new Date(sentAt.getTime() + COMMERCIAL_PAYMENT_PENDING_MS);
}
export function isPaymentPendingActive(expiresAt: string | undefined, now: number): boolean {
  if (!expiresAt) return false;
  const timestamp = Date.parse(expiresAt);
  return Number.isFinite(timestamp) && timestamp > now;
}
