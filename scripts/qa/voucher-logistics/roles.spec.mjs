// Real browser, Next routes, Auth, RLS, Storage and PostgreSQL on a disposable stack; WhatsApp simulated by meta-mock. Synthetic data only.
import { test, expect, request as pwRequest } from '@playwright/test'
import fs from 'node:fs'
import { metaCalls, blockedCalls, setMode, sha256 } from '../olva-fix01/common.mjs'
import {
  seed, base, sql, sqlAdmin, key, jpeg, guide, actor, accountSetup, mkOrder, validateV1, vr, sendVoucher, stage, action, preview,
  activate, authorizeDestination, authorizeRecipient, candidate, snapshot,
} from '../shalom-vr/lib.mjs'

const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
test.beforeAll(async () => { setMode('ok'); await accountSetup() })

const shot = (target, file) => target.screenshot({ path: `${SHOTS}/${file}.png`, animations: 'disabled' })
const history = (orderId) => sql(`select count(*)||' '||md5(coalesce(string_agg(m::text, ',' order by m.id), '')) from public.messages m
  join public.order_confirmations o on o.conversation_id = m.conversation_id where o.id = '${orderId}'`)
const current = (orderId) => snapshot(orderId).logistics.voucher_document_id
const unique = (name) => `${name} ${Date.now()}`
const section = (d) => d.getByRole('region', { name: 'Corrección de voucher Shalom' })
const uploadInput = (d) => d.locator('input[type=file][aria-label="Subir voucher"]')

async function open(page, name) {
  page.on('dialog', (x) => void x.accept())
  await page.goto('/confirmed-orders')
  // processed orders are not in the default "Confirmados" filter
  await page.getByRole('combobox', { name: 'Filtrar por estado' }).click()
  await page.getByRole('option', { name: 'Todos', exact: true }).click()
  await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click({ timeout: 30_000 })
  const d = page.getByRole('dialog', { name: /detalle/i })
  await expect(d.getByRole('heading', { name: 'Voucher', exact: true })).toBeVisible({ timeout: 30_000 })
  await d.getByRole('heading', { name: 'Voucher', exact: true }).scrollIntoViewIfNeeded()
  return d
}
async function extraUpload(page, orderId, name) {
  const r = await page.request.post('/api/orders/logistics/documents', { multipart: { request_key: key('extra'), order_id: orderId, file: { name, mimeType: 'image/jpeg', buffer: jpeg(name) } } })
  expect(r.status(), await r.text()).toBeLessThan(300)
  return (await r.json()).document.id
}
async function uploadFromScreen(page, d, name) {
  await uploadInput(d).setInputFiles({ name, mimeType: 'image/jpeg', buffer: jpeg(name) })
  await expect(d.getByText(name)).toBeVisible({ timeout: 30_000 })
  const review = page.getByRole('dialog', { name: 'Revisar voucher' })
  if (await review.waitFor({ timeout: 5000 }).then(() => true, () => false)) await page.keyboard.press('Escape')
}
async function removeFromScreen(page, d, fileName) {
  await d.locator('li', { hasText: fileName }).getByRole('button', { name: 'Más acciones' }).click()
  await shot(page, `menu-${fileName}`)
  await page.getByRole('menuitem', { name: 'Quitar voucher' }).click()
  const confirm = page.getByRole('dialog', { name: 'Quitar voucher' })
  await shot(page, `confirmar-${fileName}`)
  await confirm.getByRole('button', { name: 'Quitar voucher' }).click()
  await expect(d.locator('li', { hasText: fileName }).getByText('Rechazado')).toBeVisible({ timeout: 30_000 })
}
/** Same guide on the new voucher: the whole flow from the screen. */
async function replaceFromScreen(page, d, g, bytes, fileName) {
  const s = section(d)
  await s.getByRole('button', { name: 'Reemplazar voucher' }).click()
  const upload = page.getByRole('dialog', { name: 'Reemplazar voucher' })
  await upload.locator('select').selectOption('other')
  await upload.locator('input[type=file]').setInputFiles({ name: fileName, mimeType: 'image/jpeg', buffer: bytes })
  await upload.getByRole('button', { name: 'Guardar candidato' }).click()
  await expect(s.getByText('Voucher candidato pendiente de revisión')).toBeVisible({ timeout: 30_000 })
  await s.getByRole('button', { name: 'Revisar guía' }).click()
  const form = page.getByRole('dialog', { name: 'Revisar guía' })
  await form.getByLabel('Número Shalom').fill(g.number)
  await form.getByLabel('Código Shalom').fill(g.code)
  await form.getByLabel('Destino del nuevo voucher').fill('Lima')
  await form.getByLabel('DNI del destinatario').fill('12345678')
  await form.getByRole('button', { name: 'Guardar revisión' }).click()
  await s.getByRole('button', { name: 'Activar V2' }).click()
  await expect(s.getByText('Voucher corregido vigente')).toBeVisible({ timeout: 30_000 })
}
/** A packed, processed order: state written directly (disposable database only). */
const packed = (orderId, userId) => sqlAdmin(`set session_replication_role = replica; update public.order_logistics set status='ready_for_dispatch', packaging_mode='standard',
  evidence_document_id=gen_random_uuid(), packaging_started_at=now(), packaging_started_by='${userId}', packaging_completed_at=now(), packaging_completed_by='${userId}',
  completed_dispatch_id=gen_random_uuid() where order_id='${orderId}'`)

test('A logistics, order without voucher: same upload flow, no replacement card', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const name = unique('QA A Sin Voucher')
  const id = await mkOrder(name)
  const d = await open(logi.page, name)
  await expect(d.locator('button', { hasText: 'Subir voucher' })).toBeVisible()
  await expect(d.getByRole('button', { name: 'Reemplazar voucher' })).toHaveCount(0)
  await shot(d, 'A-logistica-sin-voucher')
  await uploadFromScreen(logi.page, d, 'primero.jpg')
  expect(snapshot(id).documents).toHaveLength(1)
})

test('B logistics, validated voucher (not yet processed, and processed without packaging): Reemplazar voucher shows', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  for (const direct of [false, true]) {
    const name = unique(direct ? 'QA B Procesado' : 'QA B Validado')
    const id = await mkOrder(name, { direct })
    await validateV1(logi.page, id)
    if (direct) expect((await sendVoucher(logi.page, id)).status()).toBe(200)
    expect(snapshot(id).logistics.status).toBe(direct ? 'ready_for_dispatch' : 'voucher_validated')
    const d = await open(logi.page, name)
    await expect(section(d).getByRole('button', { name: 'Reemplazar voucher' })).toBeVisible({ timeout: 30_000 })
    await shot(d, direct ? 'B-logistica-procesado' : 'B-logistica-validado')
  }
})

test('C + D logistics, file in review: Quitar voucher keeps history, frees a new upload and sends nothing', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const name = unique('QA C En Revision')
  const id = await mkOrder(name)
  const v1 = await validateV1(logi.page, id)
  await extraUpload(logi.page, id, 'equivocado.jpg')
  const calls = metaCalls().length
  const before = snapshot(id)
  const messages = history(id)
  const d = await open(logi.page, name)
  await shot(d, 'C-logistica-en-revision')
  await removeFromScreen(logi.page, d, 'equivocado.jpg')
  await shot(d, 'D-logistica-rechazado')
  await uploadFromScreen(logi.page, d, 'correcto.jpg')
  await shot(d, 'D-logistica-nuevo-subido')
  const after = snapshot(id)
  expect(after.documents.map((x) => x.status).sort()).toEqual(['pending_review', 'rejected', 'validated'])
  expect(current(id)).toBe(v1.docId)
  expect(after.logistics.status).toBe(before.logistics.status)
  expect(metaCalls().length).toBe(calls)
  expect(history(id)).toBe(messages)
})

test('D logistics, processed order with a stale file in review: it can be removed', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const name = unique('QA D Procesado')
  const id = await mkOrder(name, { direct: true })
  await validateV1(logi.page, id)
  await extraUpload(logi.page, id, 'sobrante.jpg')
  expect((await sendVoucher(logi.page, id)).status()).toBe(200)
  const before = snapshot(id)
  const calls = metaCalls().length
  const d = await open(logi.page, name)
  await removeFromScreen(logi.page, d, 'sobrante.jpg')
  await shot(d, 'D-logistica-procesado-rechazado')
  const after = snapshot(id)
  expect(after.logistics).toEqual(before.logistics)
  expect(after.shipment).toEqual(before.shipment)
  expect(after.dispatches).toEqual(before.dispatches)
  expect(metaCalls().length).toBe(calls)
})

test('E logistics replaces the voucher of a processed order; nothing is sent until the send button, which uses the new file', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const name = unique('QA E Reemplazo')
  const id = await mkOrder(name, { direct: true })
  const v1 = await validateV1(logi.page, id)
  expect((await sendVoucher(logi.page, id)).status()).toBe(200)
  const before = snapshot(id)
  expect(before.shipment).toMatchObject({ number: v1.number, code: v1.code })
  const calls = metaCalls().length
  const messages = history(id)
  const d = await open(logi.page, name)
  const bytes = jpeg('reemplazo')
  await replaceFromScreen(logi.page, d, v1, bytes, 'corregido.jpg')
  await shot(d, 'E-logistica-reemplazado')
  const after = snapshot(id)
  expect(after.logistics.status).toBe('ready_for_dispatch')
  expect(after.logistics.voucher_document_id).not.toBe(v1.docId)
  expect(after.documents.map((x) => x.status)).toEqual(['superseded', 'validated'])
  expect(after.shipment).toEqual(before.shipment)
  expect(after.order).toEqual(before.order)
  expect(after.dispatches).toEqual(before.dispatches)
  expect(metaCalls().length).toBe(calls)
  expect(history(id)).toBe(messages)

  await d.getByRole('button', { name: 'Enviar voucher', exact: true }).click()
  await expect(d.getByRole('button', { name: 'Voucher enviado', exact: true })).toBeVisible({ timeout: 30_000 })
  expect(metaCalls().slice(calls).map((c) => c.header.sha256)).toEqual([sha256(bytes)])
  await shot(d, 'E-logistica-enviado-nuevo')
  expect(snapshot(id).dispatches.slice(0, before.dispatches.length)).toEqual(before.dispatches)
})

test('pending replacement: Quitar voucher discards it and another can be staged', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const name = unique('QA Pendiente')
  const id = await mkOrder(name)
  const v1 = await validateV1(logi.page, id)
  expect((await stage(logi.page, id)).status()).toBe(201)
  const calls = metaCalls().length
  const d = await open(logi.page, name)
  await shot(d, 'G-logistica-reemplazo-pendiente')
  await section(d).getByRole('button', { name: 'Quitar voucher' }).click()
  await expect(section(d).getByRole('button', { name: 'Reemplazar voucher' })).toBeVisible({ timeout: 30_000 })
  await shot(d, 'G-logistica-reemplazo-quitado')
  expect(current(id)).toBe(v1.docId)
  expect((await stage(logi.page, id)).status()).toBe(201)
  expect(metaCalls().length).toBe(calls)
})

test('F logistics gains nothing on packed orders, guide, destination or DNI changes', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const sup = await actor(browser, 'supervisor')
  const name = unique('QA F Empacado')
  const packedId = await mkOrder(name)
  await validateV1(logi.page, packedId)
  packed(packedId, sup.id)
  expect((await preview(logi.page, packedId)).staging_enabled).toBe(false)
  expect((await (await stage(logi.page, packedId)).json()).error).toBe('supervisor_required')
  expect((await preview(sup.page, packedId)).staging_enabled).toBe(true)
  const d = await open(logi.page, name)
  await expect(d.getByRole('button', { name: 'Reemplazar voucher' })).toHaveCount(0)
  await shot(d, 'F-logistica-empacado')

  for (const [label, change, reason] of [
    ['guia', { g: guide() }, 'supervisor_required'],
    ['destino', { destination: 'Trujillo' }, 'supervisor_required'],
    ['dni', { dni: '87654321' }, 'supervisor_required'],
  ]) {
    const orderName = unique(`QA F ${label}`)
    const id = await mkOrder(orderName, { direct: true })
    const v1 = await validateV1(logi.page, id)
    expect((await sendVoucher(logi.page, id)).status()).toBe(200)
    const c = await candidate(logi.page, id, { g: { number: v1.number, code: v1.code }, ...change })
    const before = snapshot(id)
    expect((await preview(logi.page, id)).activation_enabled, label).toBe(false)
    const refusal = await (await activate(logi.page, id, c.id)).json()
    // the destination gate answers first for a destination change
    expect(refusal.error, label).toBe(reason)
    if (label === 'destino') expect((await (await authorizeDestination(logi.page, id, c.id)).json()).error).toBe(reason)
    if (label === 'dni') expect((await (await authorizeRecipient(logi.page, id, c.id)).json()).error).toBe(reason)
    expect(snapshot(id), label).toEqual(before)
    const dd = await open(logi.page, orderName)
    await expect(section(dd).getByRole('button', { name: 'Activar V2' })).toHaveCount(0)
    await shot(dd, `F-logistica-cambio-${label}`)
  }
})

test('supervisor: same card on a packed order, with replacement available', async ({ browser }) => {
  const sup = await actor(browser, 'supervisor')
  const name = unique('QA S Empacado')
  const id = await mkOrder(name)
  await validateV1(sup.page, id)
  packed(id, sup.id)
  const d = await open(sup.page, name)
  await expect(section(d).getByRole('button', { name: 'Reemplazar voucher' })).toBeVisible({ timeout: 30_000 })
  await shot(d, 'S-supervisor-empacado')
})

test('commercial and viewer: no controls, API refused, nothing changes', async ({ browser }) => {
  const logi = await actor(browser, 'logistics')
  const name = unique('QA Comercial')
  const id = await mkOrder(name)
  await validateV1(logi.page, id)
  const docId = await extraUpload(logi.page, id, 'revision.jpg')
  const before = snapshot(id)
  for (const role of ['commercial', 'viewer']) {
    const u = await actor(browser, role)
    for (const r of [
      await u.page.request.get(vr(id)),
      await stage(u.page, id),
      await u.page.request.post(`/api/orders/logistics/documents/${docId}/review`, { data: { action: 'reject' } }),
      await u.page.request.get(base(id)),
    ]) expect(r.status(), `${role} ${r.url()}`).toBeGreaterThanOrEqual(403)
    await u.page.goto('/confirmed-orders')
    const row = u.page.getByRole('button', { name: `Ver el pedido de ${name}` })
    if (await row.waitFor({ timeout: 15_000 }).then(() => true, () => false)) await row.click()
    await u.page.waitForTimeout(4000)
    for (const label of ['Reemplazar voucher', 'Quitar voucher', 'Subir voucher']) await expect(u.page.getByRole('button', { name: label })).toHaveCount(0)
    await shot(u.page, `comercial-${role}`)
  }
  expect(snapshot(id)).toEqual(before)
  const anon = await pwRequest.newContext({ baseURL: 'http://127.0.0.1:3100' })
  expect((await anon.get(vr(id))).status()).toBe(401)
})

test('NET no Shalom request was attempted by the application', async () => {
  expect(blockedCalls().filter((c) => /shalom/i.test(c.host))).toEqual([])
})
