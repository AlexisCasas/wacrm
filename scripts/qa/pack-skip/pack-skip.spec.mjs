// SHALOM-PACK-SKIP-01 hardening · real browser + real Next routes + Auth + RLS + PostgreSQL (disposable, synthetic). WhatsApp simulated by the
// olva-fix01 meta-mock. Screenshots of the order drawer for a simplified and a traditional order, and the packaging endpoint over real HTTP.
import { test, expect, request as pwRequest } from '@playwright/test'
import fs from 'node:fs'
import { admin, seed, login, metaCalls, blockedCalls, setMode, base, jpeg } from '../olva-fix01/common.mjs'

test.describe.configure({ mode: 'serial' })
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
let phone = 51900007000
let seq = 0

const must = (r) => {
  if (r.error) throw new Error(JSON.stringify(r.error))
  return r.data
}
const setSwitch = async (from) => must(await admin.from('order_logistics_settings').update({ shalom_voucher_direct_from: from }).eq('account_id', seed.account))
const lg = async (o) => (await admin.from('order_logistics').select('status, packaging_mode').eq('order_id', o).maybeSingle()).data
let activation

async function order(name) {
  phone += 1
  seq += 1
  const c = must(await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone: String(phone), name }).select('id').single())
  const cv = must(await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.id }).select('id').single())
  must(await admin.from('conversation_routing').insert({ conversation_id: cv.id, account_id: seed.account, stage: 'logistics', version: 1 }))
  const o = must(await admin.from('order_confirmations').insert({
    account_id: seed.account, conversation_id: cv.id, contact_id: c.id, customer_name: name, phone: String(phone), product: 'Producto sintético',
    quantity: 1, price: 99, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: `ps-${seq}`, delivery_status: 'held',
  }).select('id').single())
  return o.id
}
async function validateVoucher(page, orderId) {
  seq += 1
  const up = await page.request.post('/api/orders/logistics/documents', {
    multipart: { request_key: `ps-v-${seq}`, order_id: orderId, file: { name: `voucher-${seq}.jpg`, mimeType: 'image/jpeg', buffer: Buffer.concat([jpeg, Buffer.from(`-${seq}`)]) } },
  })
  expect(up.status(), await up.text()).toBeLessThan(300)
  const docId = (await up.json()).document.id
  const v = await page.request.post(`/api/orders/logistics/documents/${docId}/review`, { data: { action: 'validate', reviewed_data: { dni: '12345678', shalom_number: `1234567${seq % 10}`, shalom_code: 'ABCD', destination: 'Lima' } } })
  expect(v.status(), await v.text()).toBe(200)
}
async function drawer(page, name, view) {
  await page.goto('/confirmed-orders')
  if (view) {
    // an order that advanced leaves the default «Confirmados» view
    await page.getByRole('combobox', { name: 'Filtrar por estado' }).click()
    await page.getByRole('option', { name: view, exact: true }).click()
  }
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  const d = page.getByRole('dialog', { name: /detalle/i })
  await expect(d.getByRole('button', { name: /^(Enviar voucher|Voucher enviado|Reintentar voucher)$/ })).toBeVisible({ timeout: 30_000 })
  return d
}
const shot = async (d, file) => d.screenshot({ path: `${SHOTS}/${file}.png`, animations: 'disabled' })
async function expectSimplified(d) {
  await expect(d.getByText('Voucher validado', { exact: true }).first()).toBeVisible()
  await expect(d.getByText('Embalaje en proceso')).toHaveCount(0)
  await expect(d.getByRole('heading', { name: 'Embalaje', exact: true })).toHaveCount(0)
  await expect(d.getByRole('button', { name: 'Iniciar embalaje' })).toHaveCount(0)
}

test.beforeAll(async () => {
  must(await admin.from('order_payment_settings').upsert({ account_id: seed.account, order_payments_enabled: true, activated_at: '2020-01-01T00:00:00Z', balance_trusted_since: '2000-01-01T00:00:00Z' }))
  must(await admin.from('message_templates').insert({ account_id: seed.account, user_id: seed.sup, name: 'qa_voucher', language: 'es', status: 'APPROVED', header_type: 'image', category: 'Utility', body_text: 'Hola {{1}}, {{2}}, destino {{3}}' }))
  must(await admin.from('order_logistics_settings').update({ voucher_customer_template_name: 'qa_voucher', voucher_customer_template_language: 'es' }).eq('account_id', seed.account))
  must(await admin.from('whatsapp_config').update({ status: 'connected' }).eq('account_id', seed.account))
})

test('traditional order (switch OFF): four steps, packaging section and button as before', async ({ page }) => {
  await login(page, seed.emails.logi)
  const id = await order('Tradicional Prueba')
  await validateVoucher(page, id)
  const d = await drawer(page, 'Tradicional Prueba')
  await expect(d.getByText('Embalaje en proceso').first()).toBeVisible()
  await expect(d.getByRole('button', { name: 'Iniciar embalaje' })).toBeVisible()
  await shot(d, '1-tradicional')
})

test('simplified order: no packaging from the start, endpoint refuses, send makes it ready even after the switch is turned off', async ({ page }) => {
  await login(page, seed.emails.logi)
  activation = new Date(Date.now() - 1000).toISOString()
  await setSwitch(activation)
  const id = await order('Simplificado Prueba')

  let d = await drawer(page, 'Simplificado Prueba')
  expect(await lg(id)).toBeNull()
  await expect(d.getByText('Embalaje en proceso')).toHaveCount(0)
  await expect(d.getByRole('heading', { name: 'Embalaje', exact: true })).toHaveCount(0)
  await expect(d.getByRole('button', { name: 'Enviar voucher', exact: true })).toBeDisabled()
  await shot(d, '2-simplificado-pendiente-voucher')

  await validateVoucher(page, id)
  d = await drawer(page, 'Simplificado Prueba')
  await expectSimplified(d)
  await shot(d, '3-simplificado-voucher-validado')

  // the packaging endpoint over real HTTP
  const start = await page.request.post(`${base(id)}/packaging`, { data: { action: 'start' } })
  expect(start.status()).toBe(409)
  expect((await start.json()).error).toBe('packaging_not_required')
  const anon = await pwRequest.newContext({ baseURL: 'http://127.0.0.1:3100' })
  expect((await anon.post(`${base(id)}/packaging`, { data: { action: 'start' } })).status()).toBe(401)
  expect(await lg(id)).toMatchObject({ status: 'voucher_validated', packaging_mode: 'voucher_direct' })

  // switch OFF; WhatsApp rejects -> no advance
  await setSwitch(null)
  setMode('reject')
  const before = metaCalls().length
  await d.getByRole('button', { name: 'Enviar voucher', exact: true }).click()
  await expect(d.getByRole('button', { name: 'Reintentar voucher', exact: true })).toBeVisible({ timeout: 30_000 })
  expect(await lg(id)).toMatchObject({ status: 'voucher_validated' })
  await shot(d, '4-envio-fallido-no-avanza')

  // retry succeeds -> ready for dispatch, one message
  setMode('ok')
  await d.getByRole('button', { name: 'Reintentar voucher', exact: true }).click()
  await expect(d.getByRole('button', { name: 'Voucher enviado', exact: true })).toBeVisible({ timeout: 30_000 })
  await expect.poll(async () => (await lg(id)).status).toBe('ready_for_dispatch')
  expect(metaCalls().length - before).toBe(2)
  d = await drawer(page, 'Simplificado Prueba', 'Procesados')
  await expect(d.getByText('Listo para despacho').first()).toBeVisible()
  await expect(d.getByRole('heading', { name: 'Embalaje', exact: true })).toHaveCount(0)
  await expect(d.getByText('El pedido ya está listo para despacho: no se pueden subir ni validar más vouchers.')).toBeVisible()
  await expect(d.getByText('Listo para despacho (voucher enviado)').first()).toBeVisible()
  await expect(d.getByText(/El embalaje ya empezó|Embalaje completado/)).toHaveCount(0)
  await shot(d, '5-listo-para-despacho')
})

test('uncertain send: the order does not advance and a person must resolve it', async ({ page }) => {
  await login(page, seed.emails.logi)
  await setSwitch(activation)
  const id = await order('Incierto Prueba')
  await validateVoucher(page, id)
  const d = await drawer(page, 'Incierto Prueba')
  setMode('timeout')
  await d.getByRole('button', { name: 'Enviar voucher', exact: true }).click()
  await expect(d.getByRole('button', { name: 'Sí se envió' })).toBeVisible({ timeout: 30_000 })
  expect(await lg(id)).toMatchObject({ status: 'voucher_validated' })
  await shot(d, '6-envio-incierto-no-avanza')
  setMode('ok')
  await setSwitch(null)
  expect(blockedCalls().filter((c) => /shalom/i.test(c.host))).toEqual([])
})
