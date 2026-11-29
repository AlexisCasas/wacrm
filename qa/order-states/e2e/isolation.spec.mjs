// The browser has no request filter on purpose: these prove the NETWORK blocks it.
import { test, expect } from '@playwright/test'

test('browser cannot leave the internal network (HTTP, IP, IPv6, WebSocket)', async ({ page, request }) => {
  // POSITIVE CONTROLS FIRST, on a pristine page. A blocked probe only proves something if the same browser demonstrably reaches the app, and a
  // navigation from a failed-navigation page (chrome-error://) is a different, flaky transition that is not what is being tested here.
  // 1) Plain HTTP client (no browser): the app answers /login from inside the QA network. Separates "the app is down" from "the browser cannot load it".
  const plain = await request.get('/login')
  expect(plain.status(), 'plain HTTP client: GET /login').toBe(200)

  // 2) The browser itself. If it fails, say WHY (status and network error per failed request: origins only, no paths, headers or cookies).
  const failed = []
  const onFailed = (r) => failed.push(`${r.method()} ${new URL(r.url()).origin} ${r.failure()?.errorText ?? 'unknown'}`)
  page.on('requestfailed', onFailed)
  let response
  try {
    response = await page.goto('/login', { timeout: 30_000 })
  } catch (e) {
    throw new Error(`positive control failed in the browser (plain HTTP client got ${plain.status()}): ${String(e.message).split('\n')[0]}; failed requests: ${failed.join(' | ') || 'none'}`)
  } finally {
    page.off('requestfailed', onFailed)
  }
  expect(response?.status(), 'browser: GET /login').toBe(200)

  // WebSockets run from the application origin, before any navigation fails. A timeout counts as blocked.
  for (const url of ['wss://example.com', 'ws://1.1.1.1', 'ws://172.31.250.1:8999']) {
    const result = await page.evaluate((u) => new Promise((resolve) => {
      try {
        const ws = new WebSocket(u)
        ws.onopen = () => resolve('open')
        ws.onerror = () => resolve('blocked')
        setTimeout(() => resolve('blocked'), 6000)
      } catch { resolve('blocked') }
    }), url)
    expect(result, url).toBe('blocked')
  }

  // Navigations away from the network must fail. Last on purpose: afterwards the page is an error page.
  for (const url of ['https://example.com', 'https://1.1.1.1', 'https://[2606:4700:4700::1111]']) {
    await expect(page.goto(url, { timeout: 15_000 }), url).rejects.toThrow()
  }
})
