/**
 * Bounded retry for IDEMPOTENT PostgREST calls that were answered with HTTP 503.
 *
 * The self-hosted gateway returns a sporadic 503 when PostgREST closes a pooled connection with a request in flight. postgrest-js already
 * retries GET / HEAD / OPTIONS on its own; it never retries POST (every RPC) or PATCH, so those need an explicit decision per call.
 *
 * A 503 does NOT prove the statement did not run: the first attempt may have committed. Only use this where running the call twice leaves
 * the database in the same state as running it once, and where the caller handles a second answer that differs from the first (an
 * "insert if absent" reports `false` on the retry even when the first attempt inserted: check `retries`).
 */
export const GATEWAY_RETRY_DELAYS_MS: readonly number[] = [100, 300]

export async function retryOn503<R extends { error: unknown; status?: number } | null | undefined>(
  operation: string,
  call: () => PromiseLike<R>,
): Promise<{ result: R; retries: number }> {
  let result = await call()
  let retries = 0
  while (retries < GATEWAY_RETRY_DELAYS_MS.length && result?.error && result.status === 503) {
    await new Promise((resolve) => setTimeout(resolve, GATEWAY_RETRY_DELAYS_MS[retries]))
    retries += 1
    result = await call()
  }
  // Operation name and counters only: no arguments, no identifiers, no response body.
  if (retries > 0) console.warn('[gateway-retry] 503 retried', { operation, retries, recovered: !result?.error })
  return { result, retries }
}
