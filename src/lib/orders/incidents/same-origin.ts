import { NextResponse } from 'next/server'

// Cross-origin protection of the incident actions (the only state-changing route of the inbox). A session cookie alone must not be enough: SameSite=Lax
// does not stop another origin of the same site, and a `text/plain` form needs no preflight.
//
// The trusted origin comes ONLY from the server's own configuration. Host, X-Forwarded-Host and Referer are never consulted: the client or any hop
// can set them. The variable is looked up through a name, so Next reads it at RUNTIME instead of freezing the build-time value.
const SITE_URL_VARIABLE = 'NEXT_PUBLIC_SITE_URL'

export function trustedOrigin(env: Record<string, string | undefined> = process.env): string | null {
  const raw = env[SITE_URL_VARIABLE]?.trim()
  if (!raw) return null
  try {
    const url = new URL(raw)
    return url.protocol === 'https:' || url.protocol === 'http:' ? url.origin : null
  } catch {
    return null
  }
}

const refuse = (status: number, error: string) => NextResponse.json({ error }, { status, headers: { 'Cache-Control': 'no-store' } })

/**
 * The refusal for a request that must not change anything, or null when it may go on to authentication. Fail-closed:
 *   - no trusted origin configured               -> 403
 *   - Origin absent, "null" or not exactly ours  -> 403 (every browser sends Origin on a POST made with fetch)
 *   - Sec-Fetch-Site present and not same-origin -> 403 (absent is accepted: older browsers; it never replaces the Origin check)
 *   - Content-Type other than application/json   -> 415 (parameters such as charset are fine)
 */
export function refuseCrossOrigin(
  request: Request,
  env?: Record<string, string | undefined>,
  contentType: 'application/json' | 'multipart/form-data' = 'application/json',
): NextResponse | null {
  const trusted = trustedOrigin(env)
  if (!trusted) {
    console.error('[incidents] action refused: the site URL is not configured')
    return refuse(403, 'origin_not_configured')
  }
  if (request.headers.get('origin') !== trusted) return refuse(403, 'cross_origin_refused')
  const site = request.headers.get('sec-fetch-site')
  if (site !== null && site !== 'same-origin') return refuse(403, 'cross_origin_refused')
  const type = (request.headers.get('content-type') ?? '').split(';')[0].trim().toLowerCase()
  if (type !== contentType) return refuse(415, contentType === 'application/json' ? 'json_required' : 'multipart_required')
  return null
}
