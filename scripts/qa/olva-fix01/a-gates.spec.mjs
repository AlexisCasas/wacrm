// PHASE A: production-like server flags (PACKAGING and SEND unset). Real app, Auth, RLS, Storage.
import { test, expect } from '@playwright/test'
import { admin, seed, login, base, png, configureManual, metaCalls, blockedCalls } from './common.mjs'

test('packaging and send stay disabled by default; Olva selection works in Confirmados', async ({ page }) => {
  await login(page, seed.emails.sup)
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de Olva Foto' }).click()
  const drawer = page.getByRole('dialog', { name: /detalle/i })
  await drawer.getByLabel('Otras agencias — Seguimiento manual').check()
  await drawer.getByLabel('Nombre de la agencia').fill('Olva QA')
  page.once('dialog', (d) => d.accept())
  await drawer.getByRole('button', { name: 'Guardar modalidad' }).click()
  await expect(drawer.getByRole('heading', { name: /Otras agencias — Olva QA/ })).toBeVisible()

  await configureManual(page, seed.B.order)
  // read endpoints work; every packaging write is refused BEFORE auth/DB
  const list = await page.request.get(`${base(seed.A.order)}/manual-packaging/evidence`)
  expect(list.status()).toBe(200)
  expect((await list.json()).evidence).toEqual([])
  const up = await page.request.post(`${base(seed.A.order)}/manual-packaging/evidence`, {
    multipart: { request_key: 'gate-a', file: { name: 'x.png', mimeType: 'image/png', buffer: png } } })
  expect(up.status()).toBe(403)
  expect((await up.json()).error).toBe('manual_packaging_evidence_not_enabled')
  const send = await page.request.post(`${base(seed.A.order)}/manual-packaging/send`, { data: { request_key: 'gate-a-send' } })
  expect(send.status()).toBe(403)
  expect((await send.json()).error).toBe('manual_send_not_enabled')
  const start = await page.request.post(`${base(seed.A.order)}/manual-packaging/start`, { data: { receipt_document_id: '00000000-0000-4000-8000-000000000000' } })
  expect(start.status()).toBe(403)

  const { count } = await admin.from('order_manual_packaging_evidence').select('*', { count: 'exact', head: true })
  expect(count).toBe(0)
  expect(metaCalls()).toHaveLength(0)
  expect(blockedCalls()).toHaveLength(0)
})
