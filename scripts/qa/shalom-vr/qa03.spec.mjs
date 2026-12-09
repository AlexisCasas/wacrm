// SHALOM-VR QA-03 · VR-12 through the HTTP API and the browser. All server gates ON; WhatsApp simulated.
import { test, expect } from '@playwright/test'
import fs from 'node:fs'
import { setMode } from '../olva-fix01/common.mjs'
import { sql, key, actor, accountSetup, mkOrder, validateV1, activate, candidate } from './lib.mjs'

const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
test.beforeAll(async () => { setMode('ok'); await accountSetup() })

const ok = async (response) => { expect(response.status(), await response.text()).toBeLessThan(300); return response.json() }
const rejected = async (response, error = 'invalid_evidence', status = 422) => {
  const body = await response.json().catch(() => ({}))
  expect([response.status(), body.error], JSON.stringify(body)).toEqual([status, error])
}
const url = (id) => `/api/orders/payments/orders/${id}`
const panel = async (page, id) => ok(await page.request.get(url(id)))
const post = (page, id, data) => page.request.post(url(id), { data })
const register = (page, id, extra) => post(page, id, { action: 'register', request_key: key('pay'), amount: '10.00', kind: 'advance', paid_at: new Date().toISOString(), ...extra })
const confirmed = async (page, id, extra) => {
  const p = await ok(await register(page, id, extra))
  await ok(await post(page, id, { action: 'confirm', payment_id: p.payment_id, expected_version: p.row_version }))
  return p.payment_id
}
const correction = (row, extra) => ({ action: 'correct', payment_id: row.id, expected_version: row.row_version, reason: 'Monto mal digitado', request_key: key('corr'), amount: '12.00', kind: 'advance', paid_at: row.paid_at, ...extra })
const money = (p) => ({ payments: p.payments, paid: p.paid_confirmed, balance: p.pending_balance, status: p.financial_status })
async function replaced(page, name) {
  const id = await mkOrder(name)
  const v1 = await validateV1(page, id)
  return { id, v1, replace: async (label) => { const c = await candidate(page, id, { label }); await ok(await activate(page, id, c.id)); return c.id } }
}

test('F-01 F-02 API: V1, V2 and V3 cannot back a new payment and nothing is written', async ({ browser }) => {
  const { page } = await actor(browser, 'supervisor')
  const o = await replaced(page, 'QA3 Nuevos Pagos')
  const v2 = await o.replace('v2')
  const v3 = await o.replace('v3')
  const before = money(await panel(page, o.id))
  for (const doc of [o.v1.docId, v2, v3]) await rejected(await register(page, o.id, { evidence_document_id: doc }))
  expect(money(await panel(page, o.id))).toEqual(before)
})

test('F-03 F-04 API: only the payment that cites V1 keeps it, once, by a Supervisor', async ({ browser }) => {
  const { page } = await actor(browser, 'supervisor')
  const logi = await actor(browser, 'logistics')
  const o = await replaced(page, 'QA3 Pago Historico')
  const historic = await confirmed(page, o.id, { evidence_document_id: o.v1.docId })
  const other = await confirmed(page, o.id, {})
  const v2 = await o.replace('v2')
  const before = await panel(page, o.id)
  const row = (id) => before.payments.find((p) => p.id === id)

  await rejected(await post(page, o.id, correction(row(other), { evidence_document_id: o.v1.docId })))
  await rejected(await post(page, o.id, correction(row(historic), { evidence_document_id: v2 })))
  await rejected(await post(logi.page, o.id, correction(row(historic), { evidence_document_id: o.v1.docId })), 'supervisor_required', 403)
  expect(money(await panel(page, o.id))).toEqual(money(before))

  const body = correction(row(historic), { evidence_document_id: o.v1.docId })
  expect((await ok(await post(page, o.id, body))).changed).toBe(true)
  expect((await ok(await post(page, o.id, body))).changed).toBe(false)
  const after = await panel(page, o.id)
  expect(after.paid_confirmed).toBe(before.paid_confirmed + 2)
  expect(after.pending_balance).toBe(before.pending_balance - 2)
  expect(after.payments.find((p) => p.id === other)).toEqual(row(other))
  expect(after.payments.filter((p) => p.status === 'confirmed' && p.evidence_document_id === o.v1.docId)).toHaveLength(1)
})

test('F-05 F-06 API: an ordinary voucher still backs a payment; another order cannot borrow evidence', async ({ browser }) => {
  const { page } = await actor(browser, 'supervisor')
  const a = await replaced(page, 'QA3 Voucher Normal')
  const b = await replaced(page, 'QA3 Otro Pedido')
  await confirmed(page, a.id, { evidence_document_id: a.v1.docId })
  await rejected(await register(page, b.id, { evidence_document_id: a.v1.docId }))
  await a.replace('v2')
  await rejected(await register(page, b.id, { evidence_document_id: a.v1.docId }))
  expect((await panel(page, b.id)).payments).toHaveLength(0)
})

test('F-03 browser: the Supervisor corrects the historical payment keeping V1 on screen', async ({ browser }) => {
  const { page } = await actor(browser, 'supervisor')
  const name = `QA3 Pantalla ${Date.now()}`
  const o = await replaced(page, name)
  await confirmed(page, o.id, { evidence_document_id: o.v1.docId })
  await o.replace('v2')

  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  const d = page.getByRole('dialog', { name: /detalle/i })
  await d.getByRole('button', { name: 'Corregir', exact: true }).click()
  const form = d.getByRole('form', { name: /Corregir pago/ })
  await expect(form.getByText(/Comprobante vinculado/)).toBeVisible()
  await form.getByLabel('Monto (S/)').fill('15.00')
  await form.getByLabel('Motivo de la corrección (obligatorio)').fill('Monto mal digitado')
  await form.screenshot({ path: `${SHOTS}/qa3-1-corregir-pago-v1.png`, animations: 'disabled' })
  await form.getByRole('button', { name: 'Guardar corrección' }).click()
  await expect(form).toHaveCount(0, { timeout: 30_000 })
  expect(sql(`select amount::text||'|'||(evidence_document_id='${o.v1.docId}')::text from public.order_payments where order_id='${o.id}' and status='confirmed'`)).toBe('15.00|true')
})
