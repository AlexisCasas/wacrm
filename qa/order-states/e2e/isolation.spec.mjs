// The browser has no request filter on purpose: these prove the NETWORK blocks it.
import { test, expect } from '@playwright/test'

test('browser cannot leave the internal network (HTTP, IP, IPv6, WebSocket)', async ({ page }) => {
  for (const url of ['https://example.com', 'https://1.1.1.1', 'https://[2606:4700:4700::1111]']) {
    await expect(page.goto(url, { timeout: 15_000 })).rejects.toThrow()
  }
  await page.goto('/login') // positive control: the application is reachable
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
})
