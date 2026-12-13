// Provider diagnostics are deliberately allowlisted: never log a free-text error, URL, guide or credential.
const KNOWN_CODES = new Set(['rate_limited', 'shalom_rate_limited', 'upstream_unavailable', 'not_found', 'invalid_identifier', 'shalom_auth_failed', 'shalom_login_unavailable', 'orden_no_disponible', 'bad_request', 'unauthorized', 'forbidden', 'invalid_api_key'])
export function safeProviderCode(value: unknown): string | null {
  return typeof value === 'string' && (KNOWN_CODES.has(value) || /^http_[1-5][0-9]{2}$/.test(value)) ? value : null
}
export function safeRequestId(value: unknown): string | null {
  return typeof value === 'string' && /^[0-7][0-9A-HJKMNP-TV-Z]{25}$/.test(value) ? value : null
}
export function providerDiagnostics(body: unknown): { providerCode: string | null; requestId: string | null } {
  const reason = typeof body === 'object' && body !== null ? safeProviderCode((body as { degraded_reason?: unknown }).degraded_reason) : null
  const error = typeof body === 'object' && body !== null ? (body as { error?: unknown }).error : null
  if (typeof error !== 'object' || error === null) return { providerCode: reason, requestId: null }
  const e = error as { code?: unknown; request_id?: unknown }
  return { providerCode: safeProviderCode(e.code) ?? reason, requestId: safeRequestId(e.request_id) }
}
