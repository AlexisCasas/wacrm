// VRQ-01 · server WITHOUT any VR variable (production default): no API, no button, order intact.
import { test, expect } from '@playwright/test'
import { actor, accountSetup, mkOrder, validateV1, vr, stage, action, snapshot, base, anonymousId } from './lib.mjs'

test('VRQ-01 server gates OFF: every route answers 404, the screen shows nothing, even with the account flags ON', async ({ browser }) => {
  await accountSetup()
  const sup = await actor(browser, 'supervisor')
  const name = `VR Apagado ${Date.now()}`
  const id = await mkOrder(name)
  await validateV1(sup.page, id)
  const before = snapshot(id)
  for (const r of [
    await sup.page.request.get(vr(id)),
    await stage(sup.page, id),
    await action(sup.page, id, anonymousId(), { action: 'activate' }),
    await sup.page.request.get(`${vr(id)}/${anonymousId()}/url`),
  ]) {
    expect(r.status()).toBe(404)
    expect((await r.json()).error).toBe('feature_disabled')
  }
  const panel = await sup.page.request.get(base(id))
  expect((await panel.json()).voucher_replacement_preview).toBeFalsy()
  await sup.page.goto('/confirmed-orders')
  await sup.page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  const d = sup.page.getByRole('dialog', { name: /detalle/i })
  await expect(d.getByRole('button', { name: 'Enviar voucher', exact: true })).toBeVisible({ timeout: 30_000 })
  await expect(d.getByText('Corrección de voucher Shalom')).toHaveCount(0)
  await d.screenshot({ path: `${process.env.SHOTS}/vr-0-apagado.png`, animations: 'disabled' })
  expect(snapshot(id)).toEqual(before)
})
