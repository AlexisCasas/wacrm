// The "Embalaje" section in a real browser against the real app and a disposable Supabase. Synthetic data, simulated Meta.
import { test, expect } from '@playwright/test'
import fs from 'node:fs'
import { createRequire } from 'node:module'

const { metaStatus, sql } = createRequire(import.meta.url)('./webhook.cjs')
const users = JSON.parse(fs.readFileSync('scripts/qa/logistics-tags-browser/seed.json', 'utf8'))
const { orders } = JSON.parse(fs.readFileSync('scripts/qa/packaging-notice-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const calls = () => (fs.existsSync(process.env.PKN_QA_LOG) ? fs.readFileSync(process.env.PKN_QA_LOG, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [])
const next = (mode) => fs.writeFileSync(process.env.PKN_QA_MODE, mode)
const logistics = () => sql(`select coalesce(json_agg(to_jsonb(l) order by l.order_id), '[]') from public.order_logistics l`)

// Tall on purpose: the whole side panel fits in one picture.
test.use({ viewport: { width: 1600, height: 2300 }, locale: 'es-PE' })
test.describe.configure({ mode: 'serial' })

const panel = (page) => page.locator('aside').filter({ hasText: 'Gestión del pedido de esta conversación' })
const section = (page) => page.locator('section[aria-labelledby^="packaging-notice-"]')
const bars = (page) => panel(page).locator('ol[class*="grid-cols-"]')
const latest = (page) => section(page).locator('ol li').first()

async function open(page, order) {
  await page.route('**/*', (route) => (['127.0.0.1', 'localhost'].includes(new URL(route.request().url()).hostname) ? route.continue() : route.abort()))
  page.on('dialog', (d) => d.accept())
  await page.goto('/login')
  await page.locator('#email').fill(users.users.logi.email)
  await page.locator('#password').fill(users.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
  await page.goto('/inbox')
  await page.getByRole('button').filter({ hasText: order.customer }).first().click()
  await expect(bars(page)).toBeVisible({ timeout: 30_000 })
}
// The panel scrolls, so the section is also captured on its own: nothing of it is left out of the evidence.
async function shot(page, name) {
  await panel(page).screenshot({ path: `${SHOTS}/${name}.png` })
  if (await section(page).count()) await section(page).screenshot({ path: `${SHOTS}/${name}-seccion.png` })
}
const image = async (page, type, color) =>
  Buffer.from(await page.evaluate(([mime, fill]) => {
    const c = document.createElement('canvas')
    c.width = 320; c.height = 200
    const x = c.getContext('2d')
    x.fillStyle = fill; x.fillRect(0, 0, 320, 200)
    x.fillStyle = '#fff'; x.font = '24px sans-serif'; x.fillText('PAQUETE SINTETICO', 40, 105)
    return c.toDataURL(mime).split(',')[1]
  }, [type, color]), 'base64')
async function upload(page, type, color) {
  const name = type === 'image/png' ? 'paquete.png' : 'paquete.jpg'
  const saved = page.waitForResponse((r) => r.url().endsWith('/packaging-notice/photo') && r.request().method() === 'POST')
  await section(page).locator('input[type=file]').setInputFiles({ name, mimeType: type, buffer: await image(page, type, color) })
  await saved
  await expect(section(page).getByRole('button', { name: 'Reemplazar foto' })).toBeEnabled({ timeout: 30_000 })
  const photo = section(page).getByAltText('Foto del embalaje')
  await expect.poll(() => photo.evaluate((el) => el.naturalWidth).catch(() => 0), { timeout: 30_000 }).toBe(320)
}
const send = (page, label = 'Enviar al cliente') => section(page).getByRole('button', { name: label }).click()

test('old orders keep their screen: no Embalaje section', async ({ page }) => {
  await open(page, orders['antiguo-directo'])
  await expect(bars(page).locator('li')).toHaveText(['Pendiente voucher', 'Voucher validado', 'Listo para despacho'])
  await expect(section(page)).toHaveCount(0)
  await shot(page, '01-antiguo-tres-barras')
  await page.getByRole('button').filter({ hasText: orders['antiguo-embalaje'].customer }).first().click()
  await expect(bars(page).locator('li')).toHaveText(['Pendiente voucher', 'Voucher validado', 'Embalaje en proceso', 'Listo para despacho'], { timeout: 30_000 })
  await expect(section(page)).toHaveCount(0)
  await shot(page, '02-antiguo-embalaje-en-proceso')
})

test('voucher pending review: upload, replace, rejected send, retry, delivery confirmed', async ({ page }) => {
  const before = logistics()
  await open(page, orders.revision)
  await expect(section(page)).toBeVisible()
  await expect(bars(page).locator('li')).toHaveText(['Pendiente voucher', 'Voucher validado', 'Listo para despacho'])
  const barsBefore = await bars(page).innerHTML()
  await shot(page, '03-revision-sin-foto')
  await upload(page, 'image/png', '#168d62')
  await upload(page, 'image/jpeg', '#1d4ed8')
  await shot(page, '04-revision-foto-cargada')
  next('reject')
  await send(page)
  await expect(latest(page)).toContainText('Falló · no se envió', { timeout: 30_000 })
  await shot(page, '05-fallo')
  await send(page, 'Reintentar envío')
  await expect(latest(page)).toContainText('Aceptado · entrega pendiente', { timeout: 30_000 })
  await expect(section(page).getByRole('button', { name: /Enviar al cliente|Reintentar envío|Reemplazar foto/ })).toHaveCount(0)
  await shot(page, '06-aceptado-pendiente')
  // Only the photo reached the chat: an image bubble, no text, served by the app from the private file.
  const message = JSON.parse(sql(`select row_to_json(m) from public.messages m where message_id = '${calls().at(-1).id}'`))
  expect(message).toMatchObject({ content_type: 'image', content_text: null, template_name: null })
  expect(message.media_url).toMatch(/^\/api\/orders\/packaging-photos\/[0-9a-f-]{36}$/)
  // This stack has no live updates: reload the chat to read the message back.
  await page.reload()
  await page.getByRole('button').filter({ hasText: orders.revision.customer }).first().click()
  await expect(latest(page)).toContainText('Aceptado · entrega pendiente', { timeout: 30_000 })
  const bubble = page.getByRole('button', { name: 'Ver imagen', exact: true }).last()
  await expect.poll(() => bubble.locator('img').evaluate((el) => el.naturalWidth).catch(() => 0), { timeout: 30_000 }).toBe(320)
  await page.screenshot({ path: `${SHOTS}/06b-foto-en-el-chat.png` })
  await metaStatus(calls().at(-1).id, 'delivered')
  await section(page).getByRole('button', { name: 'Actualizar estado' }).click()
  await expect(latest(page)).toContainText('Entregado')
  await shot(page, '07-entregado')
  expect(await bars(page).innerHTML()).toBe(barsBefore)
  expect(logistics()).toBe(before)
})

test('voucher validated: failure before the message is saved, later failure, uncertain, one delivery', async ({ page }) => {
  const before = logistics()
  const order = orders.validado
  await open(page, order)
  await expect(bars(page).locator('li')).toHaveText(['Pendiente voucher', 'Voucher validado', 'Listo para despacho'])
  const barsBefore = await bars(page).innerHTML()
  await upload(page, 'image/png', '#7c3aed')
  await shot(page, '08-validado-foto-cargada')
  const sent = calls().length

  // The order of events that used to leave the attempt pending for ever.
  next('early_fail')
  await send(page)
  await expect(latest(page)).toContainText('Falló · Meta no lo entregó', { timeout: 60_000 })
  expect(calls().at(-1)).toMatchObject({ mode: 'early_fail', savedWhenFailed: 0 })
  expect(sql(`select status from public.messages where message_id = '${calls().at(-1).id}'`)).toBe('failed')
  await shot(page, '09-fallo-antes-de-guardar')

  await send(page, 'Reintentar envío')
  await expect(latest(page)).toContainText('Aceptado · entrega pendiente', { timeout: 30_000 })
  await metaStatus(calls().at(-1).id, 'failed')
  await section(page).getByRole('button', { name: 'Actualizar estado' }).click()
  await expect(latest(page)).toContainText('Falló · Meta no lo entregó')

  next('network')
  await send(page, 'Reintentar envío')
  await expect(latest(page)).toContainText('Incierto', { timeout: 30_000 })
  await expect(section(page).getByRole('button', { name: /Enviar al cliente|Reintentar envío/ })).toHaveCount(0)
  await shot(page, '10-incierto')
  await section(page).getByRole('button', { name: 'No llegó' }).click()
  await send(page, 'Reintentar envío')
  await expect(latest(page)).toContainText('Aceptado · entrega pendiente', { timeout: 30_000 })
  await shot(page, '11-historial-completo')

  expect(calls()).toHaveLength(sent + 4)
  expect(sql(`select string_agg(status, ',' order by attempt) from public.order_packaging_notices where order_id = '${order.orderId}'`)).toBe('undelivered,undelivered,failed,accepted')
  expect(await bars(page).innerHTML()).toBe(barsBefore)
  expect(logistics()).toBe(before)
})

test('outside the 24 h window: clear message, nothing marked as sent, retry when it opens again', async ({ page }) => {
  const order = orders.ventana
  await open(page, order)
  await upload(page, 'image/png', '#b45309')
  const sent = calls().length
  // Meta itself refuses (the window closed on its side).
  next('window')
  await send(page)
  await expect(latest(page)).toContainText('Falló · no se envió', { timeout: 30_000 })
  await expect(latest(page)).toContainText('no ha escrito en las últimas 24 horas')
  await shot(page, '12-meta-rechaza-por-24h')
  // The app already knows it is closed: no send button, no call to Meta.
  sql(`update public.messages set created_at = now() - interval '25 hours' where conversation_id = '${order.conversation}' and sender_type = 'customer'`)
  await section(page).getByRole('button', { name: 'Actualizar estado' }).click()
  await expect(section(page).getByRole('status')).toContainText('no ha escrito en las últimas 24 horas')
  await expect(section(page).getByRole('button', { name: /Enviar al cliente|Reintentar envío/ })).toHaveCount(0)
  await shot(page, '13-ventana-cerrada')
  expect(calls()).toHaveLength(sent + 1)
  // The customer writes again.
  sql(`insert into public.messages (conversation_id, sender_type, content_type, content_text) values ('${order.conversation}', 'customer', 'text', 'ya volví')`)
  await section(page).getByRole('button', { name: 'Actualizar estado' }).click()
  await send(page, 'Reintentar envío')
  await expect(latest(page)).toContainText('Aceptado · entrega pendiente', { timeout: 30_000 })
  await shot(page, '14-reintento-con-ventana-abierta')
  expect(calls()).toHaveLength(sent + 2)
})
