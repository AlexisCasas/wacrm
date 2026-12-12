// Numeric DNI or foreign resident ID; preserve leading zeros and use an exact match.
// The HTTP endpoint retains its existing request-body size guard.
export function normalizeOrderDocumentSearch(value: unknown): string | null {
  if (typeof value !== "string") return null;
  const document = value.trim();
  return /^\d+$/.test(document) ? document : null;
}
