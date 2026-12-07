// Server CONFIRM flag absent (production today): the route must refuse before touching anything.
import { test, expect } from '@playwright/test'
import { seed, login, base, metaCalls } from './common.mjs'
test('confirm is refused while the server flag is off', async ({ page }) => {
  await login(page, seed.emails.sup)
  const r = await page.request.post(`${base(seed.A.order)}/manual-packaging/confirm`, { data: { request_key: 'flag-off-0000000001', evidence_id: '00000000-0000-4000-8000-000000000000' } })
  expect(r.status()).toBe(403)
  expect((await r.json()).error).toBe('manual_confirmation_not_enabled')
  expect(metaCalls()).toHaveLength(0)
})
