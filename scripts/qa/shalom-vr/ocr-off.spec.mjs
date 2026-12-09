// SHALOM-VR OCR · provider NOT configured (the production default before OCR is enabled): the button answers with the manual-capture message and
// the review flow works exactly as before. No Gemini call is possible.
import { test, expect } from '@playwright/test'
import fs from 'node:fs'
import { setMode } from '../olva-fix01/common.mjs'
import { actor, accountSetup, mkOrder, validateV1, vr, stage, snapshot } from './lib.mjs'

const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
test.beforeAll(async () => { setMode('ok'); await accountSetup() })

test('OCR-08 without a configured provider: 503 ocr_not_configured, manual message, nothing changes', async ({ browser }) => {
  const { page } = await actor(browser, 'logistics')
  const orderId = await mkOrder('OCR Sin Proveedor')
  await validateV1(page, orderId)
  const s = await stage(page, orderId, { reason: 'other' })
  expect(s.status(), await s.text()).toBe(201)
  const candidateId = (await s.json()).candidate.id
  const before = snapshot(orderId)
  const r = await page.request.post(`${vr(orderId)}/${candidateId}/ocr`, { data: {} })
  expect([r.status(), (await r.json()).error]).toEqual([503, 'ocr_not_configured'])

  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de OCR Sin Proveedor' }).click()
  const section = page.getByRole('dialog', { name: /detalle/i }).getByRole('region', { name: 'Corrección de voucher Shalom' })
  await section.getByRole('button', { name: 'Revisar guía' }).click()
  const form = page.getByRole('dialog', { name: 'Revisar guía' })
  await form.getByRole('button', { name: 'Leer nuevo voucher con OCR' }).click()
  await expect(page.getByText('El OCR no está disponible o no reconoció el voucher. Completa los datos manualmente.')).toBeVisible({ timeout: 30_000 })
  await form.screenshot({ path: `${SHOTS}/ocr-3-sin-proveedor.png`, animations: 'disabled' })
  expect(snapshot(orderId)).toEqual(before)
})
