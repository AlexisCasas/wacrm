// SHALOM-VR QA-02 · VR-10 recipient identity and VR-11 Payments isolation. All server gates ON; WhatsApp simulated.
import { test, expect } from '@playwright/test'
import fs from 'node:fs'
import { metaCalls, setMode, sha256 } from '../olva-fix01/common.mjs'
import {
  admin, seed, base, sql, must, key, guide, actor, accountSetup, mkOrder, validateV1, sendVoucher, stage, action, preview, review,
  versions, activate, authorizeDestination, authorizeRecipient, candidate, snapshot, evidence,
} from './lib.mjs'

const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const OTHER = '87654321'

test.beforeAll(async () => {
  setMode('ok')
  await accountSetup()
  const existing = must(await admin.from('message_templates').select('id').eq('account_id', seed.account).eq('name', 'qa_summary'))
  if (!existing.length) must(await admin.from('message_templates').insert({
    account_id: seed.account, user_id: seed.sup, name: 'qa_summary', language: 'es', status: 'APPROVED', category: 'Utility',
    body_text: 'R {{1}} {{2}} dni {{3}} a {{4}} {{5}} {{6}} {{7}} {{8}} guia {{9}} {{10}}',
  }))
  must(await admin.from('order_logistics_settings').update({ summary_template_name: 'qa_summary', summary_template_language: 'es' }).eq('account_id', seed.account))
})

const ok = async (response) => { expect(response.status(), await response.text()).toBeLessThan(300); return response.json() }
const refused = async (response, reason) => {
  const body = await response.json().catch(() => ({}))
  expect(response.status(), JSON.stringify(body)).toBeGreaterThanOrEqual(400)
  expect(response.status(), JSON.stringify(body)).toBeLessThan(500)
  if (reason) expect(body.error).toBe(reason)
  return body
}
const orderDni = (id) => sql(`select coalesce(dni,'') from public.order_confirmations where id='${id}'`)
const docDni = (id) => sql(`select reviewed_data->>'dni' from public.order_documents where id='${id}'`)
const summary = (page, id) => page.request.post(`${base(id)}/customer-templates`, { data: { action: 'send_summary' } })

test('VR10-API-1 the review requires a valid DNI and writes nothing otherwise', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const id = await mkOrder('QA2 Formato DNI')
  await validateV1(logi.page, id)
  const cid = (await ok(await stage(logi.page, id))).candidate.id
  for (const dni of ['', '1234567', '1234567A', '1234567890123', null, 12345678]) {
    await refused(await action(logi.page, id, cid, { action: 'review', ...guide(), destination: 'Lima', dni, expected_version: 1 }), 'invalid_dni')
  }
  expect((await preview(logi.page, id)).candidates[0]).toMatchObject({ row_version: 1, reviewed_dni: null, reviewed_at: null })
})

test('VR10-API-2 same identity: no authorization, order untouched, V2 summary carries that DNI', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const id = await mkOrder('QA2 Mismo DNI')
  await validateV1(logi.page, id)
  const v2 = await candidate(logi.page, id)
  const p = await preview(logi.page, id)
  expect(p).toMatchObject({ current_recipient_dni: '12345678', recipient_change_required: false, activation_enabled: true })
  expect(await ok(await activate(logi.page, id, v2.id))).toMatchObject({ changed: true, recipient_changed: false })
  expect(orderDni(id)).toBe('')
  expect(snapshot(id).edits).toBe(0)
  const calls = metaCalls().length
  await ok(await summary(logi.page, id))
  expect(JSON.stringify(metaCalls().slice(calls)[0].body)).toContain('12345678')
})

test('VR10-API-3 different identity: Supervisor + reason + customer confirmation; old DNI kept as history; notices use the new one', async ({ browser }, info) => {
  const logi = await actor(browser, 'logistics')
  const sup = await actor(browser, 'supervisor')
  const comm = await actor(browser, 'commercial')
  const id = await mkOrder('QA2 Otro DNI')
  const v1 = await validateV1(logi.page, id)
  const v2 = await candidate(logi.page, id, { dni: OTHER })
  const before = snapshot(id)
  const v = await versions(sup.page, id, v2.id)
  expect(await preview(logi.page, id)).toMatchObject({ recipient_change_required: true, recipient_authorized: false, recipient_authorization_enabled: false, activation_enabled: false })
  await refused(await activate(logi.page, id, v2.id, v), 'supervisor_required')
  await refused(await activate(sup.page, id, v2.id, v), 'recipient_change_requires_separate_approval')
  await refused(await authorizeRecipient(logi.page, id, v2.id, {}, v), 'supervisor_required')
  await refused(await authorizeRecipient(comm.page, id, v2.id, {}, v))
  await refused(await authorizeRecipient(sup.page, id, v2.id, { reason: 'corto' }, v), 'reason_and_customer_ack_required')
  await refused(await authorizeRecipient(sup.page, id, v2.id, { customer_confirmed: false }, v), 'reason_and_customer_ack_required')
  expect(snapshot(id)).toEqual(before)

  expect(await ok(await authorizeRecipient(sup.page, id, v2.id))).toMatchObject({ changed: true, activated: false })
  expect((await ok(await authorizeRecipient(sup.page, id, v2.id))).changed).toBe(false)
  expect(snapshot(id)).toEqual({ ...before, recipient_authorizations: 1 })
  expect(await ok(await activate(sup.page, id, v2.id))).toMatchObject({ changed: true, recipient_changed: true, destination_changed: false })
  const after = snapshot(id)
  await evidence(info, 'before-after', { before, after })
  expect(after.order).toEqual({ ...before.order, dni: OTHER })
  expect(after.financials).toEqual(before.financials)
  expect(docDni(v1.docId)).toBe('12345678')
  expect(docDni(v2.id)).toBe(OTHER)
  expect(sql(`select previous_dni||'>'||new_dni from public.order_voucher_recipient_authorizations where order_id='${id}'`)).toBe(`12345678>${OTHER}`)

  const calls = metaCalls().length
  await ok(await summary(sup.page, id))
  await ok(await sendVoucher(sup.page, id))
  const sent = metaCalls().slice(calls)
  expect(JSON.stringify(sent[0].body)).toContain(OTHER)
  expect(JSON.stringify(sent[0].body)).not.toContain('12345678')
  expect(sent[1].header.sha256).toBe(sha256(v2.bytes))

  // V3 keeps the confirmed identity: the previous one is a CHANGE again, never silently reused
  const v3 = await candidate(sup.page, id, { label: 'v3', dni: '12345678' })
  expect(await preview(sup.page, id)).toMatchObject({ current_recipient_dni: OTHER, recipient_change_required: true })
  await refused(await activate(sup.page, id, v3.id), 'recipient_change_requires_separate_approval')
  await ok(await action(sup.page, id, v3.id, { action: 'withdraw', expected_version: 2 }))
  const v3b = await candidate(sup.page, id, { label: 'v3b', dni: OTHER })
  expect(await ok(await activate(sup.page, id, v3b.id))).toMatchObject({ recipient_changed: false })
  expect(docDni(v3b.id)).toBe(OTHER)
})

test('VR10-API-4 a new review or logistics version invalidates the recipient authorization; destination and recipient need one each', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('QA2 Doble Cambio')
  await validateV1(sup.page, id)
  const v2 = await candidate(sup.page, id, { reason: 'customer_change', destination: 'Trujillo', dni: OTHER })
  await ok(await authorizeRecipient(sup.page, id, v2.id))
  await refused(await activate(sup.page, id, v2.id), 'destination_change_requires_separate_approval')
  await ok(await authorizeDestination(sup.page, id, v2.id))
  sql(`update public.order_logistics set version=version+1 where order_id='${id}'`)
  expect((await preview(sup.page, id)).recipient_authorized).toBe(false)
  await ok(await review(sup.page, id, v2.id, { ...guide(), destination: 'Trujillo', dni: OTHER, version: 2 }))
  await ok(await authorizeDestination(sup.page, id, v2.id))
  await refused(await activate(sup.page, id, v2.id), 'recipient_change_requires_separate_approval')
  await ok(await authorizeRecipient(sup.page, id, v2.id))
  expect(await ok(await activate(sup.page, id, v2.id))).toMatchObject({ destination_changed: true, recipient_changed: true })
  expect(sql(`select string_agg(k, ',' order by k) from public.order_edits e, lateral jsonb_object_keys(e.changes) k where e.order_id='${id}'`)).toBe('destination,dni')
})

const pay = (page, id) => `/api/orders/payments/orders/${id}`
const panel = async (page, id) => ok(await page.request.get(pay(page, id)))
const register = (page, id, extra) => page.request.post(pay(page, id), { data: { action: 'register', request_key: key('pay'), amount: '40.00', kind: 'advance', paid_at: new Date().toISOString(), ...extra } })

test('VR11-API-1 a corrected voucher is never suggested; the ordinary voucher still is and still works as evidence', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('QA2 Pago Sin Registrar')
  const v1 = await validateV1(sup.page, id)
  expect((await panel(sup.page, id)).voucher_candidate).toMatchObject({ id: v1.docId })
  const v2 = await candidate(sup.page, id)
  await ok(await activate(sup.page, id, v2.id))
  expect((await panel(sup.page, id)).voucher_candidate).toBeNull()
  const v3 = await candidate(sup.page, id, { label: 'v3' })
  await ok(await activate(sup.page, id, v3.id))
  expect((await panel(sup.page, id)).voucher_candidate).toBeNull()
  // a payment with its own proof is unaffected
  const up = await sup.page.request.post(`${pay(sup.page, id)}/evidence`, { multipart: { request_key: key('proof'), file: { name: 'yape.png', mimeType: 'image/png', buffer: Buffer.from('89504e470d0a1a0a0000000d49484452', 'hex') } } })
  const proof = await ok(up)
  await ok(await register(sup.page, id, { evidence_document_id: proof.document_id ?? proof.document?.id }))
})

test('VR11-API-2 a confirmed payment that cites V1 survives the replacement: same amounts, evidence readable and correctable', async ({ browser }, info) => {
  const sup = await actor(browser, 'supervisor')
  const id = await mkOrder('QA2 Pago Con V1')
  const v1 = await validateV1(sup.page, id)
  const p = await ok(await register(sup.page, id, { evidence_document_id: v1.docId }))
  await ok(await sup.page.request.post(pay(sup.page, id), { data: { action: 'confirm', payment_id: p.payment_id, expected_version: p.row_version } }))
  const before = await panel(sup.page, id)
  const v2 = await candidate(sup.page, id)
  await ok(await activate(sup.page, id, v2.id))
  const after = await panel(sup.page, id)
  await evidence(info, 'payments', { before: before.payments, after: after.payments })
  expect(after.payments).toEqual(before.payments)
  expect(after).toMatchObject({ paid_confirmed: before.paid_confirmed, pending_balance: before.pending_balance, financial_status: before.financial_status, voucher_candidate: null })
  const url = await ok(await sup.page.request.get(`/api/orders/payments/documents/${v1.docId}/url`))
  expect(sha256(Buffer.from(await (await fetch(url.url)).arrayBuffer()))).toBe(sha256(v1.bytes))
  const row = after.payments[0]
  await ok(await sup.page.request.post(pay(sup.page, id), { data: { action: 'correct', payment_id: row.id, expected_version: row.row_version, reason: 'Monto mal digitado', request_key: key('corr'), amount: '45.00', kind: 'advance', paid_at: row.paid_at, evidence_document_id: v1.docId } }))
  const corrected = await panel(sup.page, id)
  expect(corrected.paid_confirmed).toBe(45)
  expect(corrected.payments.filter((x) => x.status === 'confirmed').map((x) => x.evidence_document_id)).toEqual([v1.docId])
})

async function drawer(page, name) {
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
  const d = page.getByRole('dialog', { name: /detalle/i })
  await expect(d.getByRole('button', { name: /^(Enviar voucher|Voucher enviado|Reintentar voucher)$/ })).toBeVisible({ timeout: 30_000 })
  return d
}

test('VR10-UI-1 + VR11-UI-1 browser: type the new DNI, authorize it, activate; Payments offers no proof for the corrected voucher', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const { page } = sup
  page.on('dialog', (d) => void d.accept())
  const name = `QA2 Pantalla ${Date.now()}`
  const id = await mkOrder(name)
  await validateV1(page, id)

  let d = await drawer(page, name)
  await d.getByRole('button', { name: 'Registrar pago' }).click()
  await expect(d.getByText('Comprobante vinculado: voucher-v1.jpg')).toBeVisible()
  await d.screenshot({ path: `${SHOTS}/qa2-1-pago-voucher-normal.png`, animations: 'disabled' })

  const cid = (await ok(await stage(page, id))).candidate.id
  d = await drawer(page, name)
  const section = d.getByRole('region', { name: 'Corrección de voucher Shalom' })
  await section.getByRole('button', { name: 'Revisar guía' }).click()
  const form = page.getByRole('dialog', { name: 'Revisar guía' })
  const g = guide()
  await form.getByLabel('Número Shalom').fill(g.number)
  await form.getByLabel('Código Shalom').fill(g.code)
  await form.getByLabel('Destino del nuevo voucher').fill('Lima')
  await expect(form.getByText('DNI del voucher vigente: 12345678')).toBeVisible()
  await form.getByLabel('DNI del destinatario').fill(OTHER)
  await form.screenshot({ path: `${SHOTS}/qa2-2-revision-dni.png`, animations: 'disabled' })
  await form.getByRole('button', { name: 'Guardar revisión' }).click()
  await expect(section.getByText('Un Supervisor debe autorizar el cambio de destinatario antes de activar V2.')).toBeVisible({ timeout: 30_000 })
  await expect(section.getByRole('button', { name: 'Activar V2' })).toHaveCount(0)
  await section.getByRole('button', { name: 'Autorizar cambio de destinatario' }).click()
  const auth = page.getByRole('dialog', { name: 'Autorizar cambio de destinatario' })
  const save = auth.getByRole('button', { name: 'Registrar autorización' })
  await auth.getByRole('textbox').fill('Cliente pide que recoja un familiar')
  await expect(save).toBeDisabled()
  await auth.getByRole('checkbox').check()
  await auth.screenshot({ path: `${SHOTS}/qa2-3-autorizar-destinatario.png`, animations: 'disabled' })
  await save.click()
  await section.getByRole('button', { name: 'Activar V2' }).click()
  await expect(section.getByText('Voucher corregido vigente')).toBeVisible({ timeout: 30_000 })
  expect(orderDni(id)).toBe(OTHER)
  expect(docDni(cid)).toBe(OTHER)

  d = await drawer(page, name)
  await d.getByRole('button', { name: 'Registrar pago' }).click()
  await expect(d.getByText(/Comprobante vinculado/)).toHaveCount(0)
  await d.screenshot({ path: `${SHOTS}/qa2-4-pago-sin-sugerencia.png`, animations: 'disabled' })
})
