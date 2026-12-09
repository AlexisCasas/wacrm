// SHALOM-VR OCR · «Leer nuevo voucher con OCR» for a pending V2/V3 candidate. Real browser, Next routes, Auth, RLS, Storage and PostgreSQL.
// Gemini and WhatsApp are simulated (gemini-mock.cjs / meta-mock.cjs); no network leaves the runner. The server runs with the four VR gates ON and the
// EXISTING Gemini provider configured against the simulated endpoint. The OCR only SUGGESTS: it must never write, activate, authorize or send.
import { test, expect } from '@playwright/test'
import fs from 'node:fs'
import { metaCalls, blockedCalls, setMode, login } from '../olva-fix01/common.mjs'
import { admin, seed, sql, must, actor, accountSetup, mkOrder, validateV1, vr, stage, action, review, preview, snapshot, guide } from './lib.mjs'
import { request as pwRequest } from '@playwright/test'

const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const CTRL = process.env.GEMINI_MOCK_CONTROL
const LOG = process.env.GEMINI_MOCK_LOG
const gemini = (mode = 'ok', extra = {}) => fs.writeFileSync(CTRL, JSON.stringify({ mode, ...extra }))
const geminiCalls = () => (fs.existsSync(LOG) ? fs.readFileSync(LOG, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)) : [])
const ocrUrl = (orderId, candidateId) => `${vr(orderId)}/${candidateId}/ocr`
const pendingV2 = async (page, name) => {
  const orderId = await mkOrder(name)
  await validateV1(page, orderId)
  const s = await stage(page, orderId, { reason: 'other' })
  expect(s.status(), await s.text()).toBe(201)
  return { orderId, candidateId: (await s.json()).candidate.id }
}
const counts = (orderId) => JSON.parse(sql(`select jsonb_build_object(
  'docs',(select jsonb_agg(jsonb_build_object('v',version,'s',status,'ocr',ocr_result is not null,'ocr_status',ocr_status) order by version) from public.order_documents where order_id='${orderId}'),
  'events',(select count(*) from public.order_voucher_replacement_events where order_id='${orderId}'),
  'activations',(select count(*) from public.order_voucher_replacement_activations where order_id='${orderId}'),
  'dest_auth',(select count(*) from public.order_voucher_destination_authorizations where order_id='${orderId}'),
  'recipient_auth',(select count(*) from public.order_voucher_recipient_authorizations where order_id='${orderId}'),
  'candidate',(select jsonb_build_object('status',status,'reviewed',reviewed_at is not null,'number',reviewed_guide_number) from public.order_voucher_replacement_candidates where order_id='${orderId}' order by created_at desc limit 1),
  'objects',(select count(*) from storage.objects where bucket_id='order-docs' and name like '%/orders/${orderId}/%'))`))

test.beforeAll(async () => { setMode('ok'); gemini('ok'); await accountSetup() })
test.beforeEach(() => gemini('ok'))

test('OCR-01 browser: the worker reads the new voucher, corrects it and saves; V2 is NOT activated and nothing else changes', async ({ browser }, testInfo) => {
  const { page } = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(page, 'OCR Revision UI')
  const before = snapshot(orderId)
  const metaBefore = metaCalls().length
  const stored = counts(orderId)

  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de OCR Revision UI' }).click()
  const d = page.getByRole('dialog', { name: /detalle/i })
  const section = d.getByRole('region', { name: 'Corrección de voucher Shalom' })
  await section.getByRole('button', { name: 'Revisar guía' }).click()
  const form = page.getByRole('dialog', { name: 'Revisar guía' })
  const read = form.getByRole('button', { name: 'Leer nuevo voucher con OCR' })
  await expect(read).toBeVisible()
  await expect(form.getByText(/Lectura sugerida\. Verifica y corrige los cuatro campos/)).toBeVisible()
  await expect(form.getByLabel('Número Shalom')).toHaveValue('')
  await expect(form.getByRole('button', { name: 'Guardar revisión' })).toBeDisabled()
  expect(geminiCalls()).toHaveLength(0) // opening the dialog reads nothing

  await read.click()
  await expect(form.getByLabel('Número Shalom')).toHaveValue('700123456', { timeout: 30_000 })
  await expect(form.getByLabel('Código Shalom')).toHaveValue('AB12')
  await expect(form.getByLabel('Destino del nuevo voucher')).toHaveValue('AREQUIPA')
  await expect(form.getByLabel('DNI del destinatario')).toHaveValue('87654321')
  await form.screenshot({ path: `${SHOTS}/ocr-1-sugerencia.png`, animations: 'disabled' })

  // reading is only a suggestion: nothing is saved, activated, authorized or sent and nothing is persisted
  expect(counts(orderId)).toEqual(stored)
  expect(counts(orderId).candidate).toMatchObject({ status: 'pending_review', reviewed: false })
  expect(snapshot(orderId)).toEqual(before)
  expect(geminiCalls()).toHaveLength(1)
  expect(geminiCalls()[0]).toMatchObject({ t: 'gemini', has_key: true, mime: 'image/jpeg', method: 'POST' })
  expect(metaCalls()).toHaveLength(metaBefore)

  // the worker corrects what the OCR got wrong, then saves
  await form.getByLabel('Destino del nuevo voucher').fill('Lima')
  const g = guide()
  await form.getByLabel('Número Shalom').fill(g.number)
  await form.getByRole('button', { name: 'Guardar revisión' }).click()
  await expect(section.getByText('Guía revisada · pendiente de aprobación final')).toBeVisible({ timeout: 30_000 })
  await expect.poll(() => counts(orderId).candidate?.reviewed, { timeout: 30_000 }).toBe(true)
  const after = counts(orderId)
  expect(after.candidate).toMatchObject({ status: 'pending_review', reviewed: true, number: g.number })
  expect(after.docs.map((x) => `${x.v}:${x.s}`)).toEqual(['1:validated']) // the candidate lives in its own table; V2 becomes a document only on activation
  expect(after.activations).toBe(0)
  expect(after.dest_auth + after.recipient_auth).toBe(0)
  expect(after.docs.some((x) => x.ocr)).toBe(false) // OCR output is never persisted
  const now = snapshot(orderId)
  expect(now.logistics).toEqual(before.logistics)
  expect(now.shipment).toEqual(before.shipment)
  expect(now.financials).toEqual(before.financials)
  expect(now.payments).toBe(before.payments)
  expect(now.dispatches).toEqual(before.dispatches)
  expect(metaCalls()).toHaveLength(metaBefore)
  expect(blockedCalls().filter((c) => c.host === 'generativelanguage.googleapis.com')).toHaveLength(0)
})

test('OCR-02 reading: number, code, destination and DNI come back; fields the screen does not use never do', async ({ browser }) => {
  const { page } = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(page, 'OCR Lectura API')
  const r = await page.request.post(ocrUrl(orderId, candidateId), { data: {} })
  expect(r.status(), await r.text()).toBe(200)
  expect(r.headers()['cache-control']).toBe('no-store')
  const text = await r.text()
  expect(JSON.parse(text)).toEqual({ fields: { number: '700123456', code: 'AB12', destination: 'AREQUIPA', dni: '87654321' } })
  expect(text).not.toContain('Persona Sintetica')
  expect(text).not.toContain('51900000001')
})

test('OCR-03 provider failures: typed answer, no provider text, nothing written, manual capture still possible', async ({ browser }, testInfo) => {
  const { page } = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(page, 'OCR Fallos')
  const before = counts(orderId)
  for (const [mode, status, error] of [['http500', 502, 'ocr_provider_error'], ['http429', 502, 'ocr_rate_limited'], ['invalid', 502, 'ocr_invalid_response'], ['truncated', 502, 'ocr_invalid_response']]) {
    gemini(mode)
    const r = await page.request.post(ocrUrl(orderId, candidateId), { data: {} })
    const text = await r.text()
    expect([mode, r.status(), JSON.parse(text).error]).toEqual([mode, status, error])
    expect(text).not.toContain('secret'); expect(text).not.toContain('quota'); expect(text).not.toContain('qa-synthetic-key')
  }
  gemini('hang')
  const slow = await page.request.post(ocrUrl(orderId, candidateId), { data: {}, timeout: 60_000 })
  expect([slow.status(), (await slow.json()).error]).toEqual([504, 'ocr_timeout'])
  expect(counts(orderId)).toEqual(before)
  // the screen says so and the worker can still type everything
  gemini('http500')
  await page.goto('/confirmed-orders')
  await page.getByRole('button', { name: 'Ver el pedido de OCR Fallos' }).click()
  const section = page.getByRole('dialog', { name: /detalle/i }).getByRole('region', { name: 'Corrección de voucher Shalom' })
  await section.getByRole('button', { name: 'Revisar guía' }).click()
  const form = page.getByRole('dialog', { name: 'Revisar guía' })
  await form.getByRole('button', { name: 'Leer nuevo voucher con OCR' }).click()
  await expect(page.getByText('El OCR no está disponible o no reconoció el voucher. Completa los datos manualmente.')).toBeVisible({ timeout: 30_000 })
  await expect(form.getByLabel('Número Shalom')).toHaveValue('')
  await form.screenshot({ path: `${SHOTS}/ocr-2-error-manual.png`, animations: 'disabled' })
  const g = guide()
  await form.getByLabel('Número Shalom').fill(g.number)
  await form.getByLabel('Código Shalom').fill('MAN1')
  await form.getByLabel('Destino del nuevo voucher').fill('Lima')
  await form.getByLabel('DNI del destinatario').fill('12345678')
  await expect(form.getByRole('button', { name: 'Guardar revisión' })).toBeEnabled()
})

test('OCR-04 low confidence, doubtful and incomplete fields come back empty (never guessed)', async ({ browser }) => {
  const { page } = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(page, 'OCR Confianza')
  gemini('ok', { fields: { shalom_number: { value: '700123456', confidence: 0.6 }, destination: { value: null, confidence: 0 }, dni: { value: '1234', confidence: 0.99 } }, doubtful: ['shalom_code'] })
  const r = await page.request.post(ocrUrl(orderId, candidateId), { data: {} })
  expect(await r.json()).toEqual({ fields: { number: '', code: '', destination: '', dni: '' } })
  gemini('ok', { fields: { dni: { value: '87654321', confidence: 0.8 }, shalom_number: { value: '70012', confidence: 0.99 } } })
  expect(await (await page.request.post(ocrUrl(orderId, candidateId), { data: {} })).json()).toEqual({ fields: { number: '', code: 'AB12', destination: 'AREQUIPA', dni: '87654321' } })
})

test('OCR-05 permissions: commercial, viewer, anonymous, other account and a switched-off account get nothing; the provider is never called', async ({ browser }) => {
  const { page } = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(page, 'OCR Permisos')
  const before = geminiCalls().length
  const stored = counts(orderId)

  const commercial = await actor(browser, 'commercial')
  expect((await commercial.page.request.post(ocrUrl(orderId, candidateId), { data: {} })).status()).toBe(403)
  const viewer = await actor(browser, 'viewer')
  expect((await viewer.page.request.post(ocrUrl(orderId, candidateId), { data: {} })).status()).toBe(403)
  const anonymous = await pwRequest.newContext({ baseURL: 'http://127.0.0.1:3100' })
  expect((await anonymous.post(ocrUrl(orderId, candidateId), { data: {} })).status()).toBe(401)
  expect((await page.request.post(ocrUrl(orderId, candidateId), { data: {}, headers: { 'sec-fetch-site': 'cross-site' } })).status()).toBe(403)
  expect((await page.request.post(ocrUrl(orderId, 'not-a-uuid'), { data: {} })).status()).toBe(400)

  // another account, with the switch ON for ITS account, still cannot read this candidate
  const outsider = await browser.newContext({ baseURL: 'http://127.0.0.1:3100', locale: 'es-PE' })
  const outPage = await outsider.newPage()
  await login(outPage, seed.emails.out)
  must(await admin.from('order_logistics_settings').upsert({ account_id: seed.outAccount, shalom_voucher_replacement_enabled: true }, { onConflict: 'account_id' }))
  try {
    const r = await outPage.request.post(ocrUrl(orderId, candidateId), { data: {} })
    expect([r.status(), (await r.json()).error]).toEqual([404, 'not_found'])
  } finally {
    must(await admin.from('order_logistics_settings').update({ shalom_voucher_replacement_enabled: false }).eq('account_id', seed.outAccount))
  }

  await accountSetup({ replacement: false, destination: false })
  try {
    const r = await page.request.post(ocrUrl(orderId, candidateId), { data: {} })
    expect([r.status(), (await r.json()).error]).toEqual([403, 'feature_disabled'])
  } finally { await accountSetup() }

  expect(geminiCalls().length).toBe(before)
  expect(counts(orderId)).toEqual(stored)
})

test('OCR-06 a candidate that is no longer pending cannot be read', async ({ browser }) => {
  const { page } = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(page, 'OCR Cerrada')
  const p = await preview(page, orderId)
  const w = await action(page, orderId, candidateId, { action: 'withdraw', expected_version: p.candidates[0].row_version })
  expect(w.status(), await w.text()).toBeLessThan(300)
  const before = geminiCalls().length
  const r = await page.request.post(ocrUrl(orderId, candidateId), { data: {} })
  expect([r.status(), (await r.json()).error]).toEqual([409, 'candidate_closed'])
  expect(geminiCalls().length).toBe(before)
})

test('OCR-07 rate limit: 10 readings per minute per user; the 11th is 429 and another user is not affected', async ({ browser }) => {
  const a = await actor(browser, 'logistics')
  const { orderId, candidateId } = await pendingV2(a.page, 'OCR Limite')
  const statuses = []
  for (let i = 0; i < 11; i += 1) statuses.push((await a.page.request.post(ocrUrl(orderId, candidateId), { data: {} })).status())
  expect(statuses.slice(0, 10)).toEqual(Array(10).fill(200))
  expect(statuses[10]).toBe(429)
  const b = await actor(browser, 'logistics')
  expect((await b.page.request.post(ocrUrl(orderId, candidateId), { data: {} })).status()).toBe(200)
})
