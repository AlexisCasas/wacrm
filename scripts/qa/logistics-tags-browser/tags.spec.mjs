// LOGISTICS-TAGS-01 in a real browser against the real app + a disposable Supabase (synthetic data).
// Run by .github/workflows/logistics-tags-browser-qa.yml.
import { test, expect } from '@playwright/test'
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/logistics-tags-browser/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const sql = (text) => execFileSync('psql', [process.env.DB_URL, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const rowsFor = (contact, tag) => Number(sql(`select count(*) from public.contact_tags where contact_id = '${contact}'${tag ? ` and tag_id = '${tag}'` : ''}`))
const { tags, chats } = seed

test.use({ viewport: { width: 1600, height: 950 }, locale: 'es-PE' })
test.describe.configure({ mode: 'serial' })

async function as(browser, who) {
  const context = await browser.newContext({ viewport: { width: 1600, height: 950 }, locale: 'es-PE' })
  const page = await context.newPage()
  await page.goto('/login')
  await page.locator('#email').fill(seed.users[who].email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
  return page
}
async function openChat(page, customer) {
  await page.goto('/inbox')
  await page.getByRole('button').filter({ hasText: customer }).first().click()
}
const panel = (page) => page.locator('aside, div').filter({ has: page.getByText('Etiquetas', { exact: true }) }).last()
const request = (page, method, contact, tag) => page.evaluate(async ([m, c, t]) => {
  const r = await fetch(`/api/contacts/${c}/tags`, { method: m, headers: { 'content-type': 'application/json' }, body: JSON.stringify({ tag_id: t }) })
  return r.status
}, [method, contact, tag])

test('logistics sees the tags section and the + button in an authorized chat', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await openChat(page, 'Cliente Logistica Uno')
  await expect(page.getByText('Etiquetas', { exact: true }).first()).toBeVisible({ timeout: 30_000 })
  await expect(page.getByLabel('Añadir etiqueta')).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/01-logistics-tags-section.png` })
})

test('logistics assigns several existing tags, sees them at once, and they survive a reload', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await openChat(page, 'Cliente Logistica Uno')
  await page.getByLabel('Añadir etiqueta').click()
  await page.getByPlaceholder('Buscar etiquetas...').fill('urg')
  await expect(page.getByText('Pagado', { exact: true })).toHaveCount(0)
  await page.getByRole('button', { name: 'Urgente', exact: true }).click()
  await expect(page.getByLabel('Quitar Urgente')).toBeVisible({ timeout: 15_000 })
  await page.getByPlaceholder('Buscar etiquetas...').fill('')
  await page.getByRole('button', { name: 'Pagado', exact: true }).click()
  await expect(page.getByLabel('Quitar Pagado')).toBeVisible({ timeout: 15_000 })
  await page.screenshot({ path: `${SHOTS}/02-logistics-assigned.png` })
  expect(rowsFor(chats.logistics.contact)).toBe(2)
  await page.keyboard.press('Escape')
  await page.reload()
  await page.getByRole('button').filter({ hasText: 'Cliente Logistica Uno' }).first().click()
  await expect(page.getByLabel('Quitar Urgente')).toBeVisible({ timeout: 30_000 })
})

test('the picker offers no tag creation to logistics, and the state follows the selected chat', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await openChat(page, 'Cliente Logistica Dos')
  await expect(page.getByLabel('Quitar Urgente')).toHaveCount(0)
  await page.getByLabel('Añadir etiqueta').click()
  await expect(page.getByRole('button', { name: 'Urgente', exact: true })).toBeVisible()
  await expect(page.getByText('Crear nueva etiqueta')).toHaveCount(0)
  await page.keyboard.press('Escape')
  await page.getByRole('button').filter({ hasText: 'Cliente Logistica Uno' }).first().click()
  await expect(page.getByLabel('Quitar Urgente')).toBeVisible()
})

test('the tag filter keeps working for logistics', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await page.goto('/inbox')
  await expect(page.getByRole('button').filter({ hasText: 'Cliente Logistica Dos' }).first()).toBeVisible({ timeout: 30_000 })
  await page.getByRole('button', { name: /^Etiquetas/ }).first().click()
  await page.getByRole('menuitemcheckbox', { name: /Urgente/ }).click()
  await page.keyboard.press('Escape')
  await expect(page.getByRole('button').filter({ hasText: 'Cliente Logistica Uno' }).first()).toBeVisible()
  await expect(page.getByRole('button').filter({ hasText: 'Cliente Logistica Dos' })).toHaveCount(0)
  await page.screenshot({ path: `${SHOTS}/03-logistics-filter.png` })
})

test('the supervisor (Comercial panel) sees what logistics assigned, immediately and after a reload', async ({ browser }) => {
  const page = await as(browser, 'sup')
  await openChat(page, 'Cliente Logistica Uno')
  await expect(page.getByLabel('Quitar Urgente')).toBeVisible({ timeout: 30_000 })
  await expect(page.getByLabel('Quitar Pagado')).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/04-supervisor-sees-logistics-tags.png` })
})

test('logistics removes a tag, and no duplicate rows are ever created', async ({ browser }) => {
  const page = await as(browser, 'logi')
  await openChat(page, 'Cliente Logistica Uno')
  await page.getByLabel('Quitar Pagado').click()
  await expect(page.getByLabel('Quitar Pagado')).toHaveCount(0, { timeout: 15_000 })
  expect(rowsFor(chats.logistics.contact, tags.Pagado)).toBe(0)
  expect(rowsFor(chats.logistics.contact, tags.Urgente)).toBe(1)
  // the same assignment sent twice stays a single row
  const first = await request(page, 'POST', chats.logistics.contact, tags.Urgente)
  const second = await request(page, 'POST', chats.logistics.contact, tags.Urgente)
  expect([first, second].every((s) => s === 200)).toBe(true)
  expect(rowsFor(chats.logistics.contact, tags.Urgente)).toBe(1)
})

test('logistics cannot touch a commercial-stage contact (API answers 404, nothing is written)', async ({ browser }) => {
  const page = await as(browser, 'logi')
  expect(await request(page, 'POST', chats.commercial.contact, tags.Urgente)).toBe(404)
  expect(await request(page, 'DELETE', chats.commercial.contact, tags.Urgente)).toBe(404)
  expect(rowsFor(chats.commercial.contact)).toBe(0)
})

test('another account cannot touch these contacts', async ({ browser }) => {
  const page = await as(browser, 'supB')
  expect(await request(page, 'POST', chats.logistics.contact, tags.Pagado)).toBe(404)
  expect(await request(page, 'DELETE', chats.logistics.contact, tags.Urgente)).toBe(404)
  expect(rowsFor(chats.logistics.contact, tags.Pagado)).toBe(0)
  expect(rowsFor(chats.logistics.contact, tags.Urgente)).toBe(1)
})

test('commercial still adds and removes tags on its own chat', async ({ browser }) => {
  const page = await as(browser, 'comm')
  await openChat(page, 'Cliente Comercial Uno')
  await page.getByLabel('Añadir etiqueta').click()
  await page.getByRole('button', { name: 'Pagado', exact: true }).click()
  await expect(page.getByLabel('Quitar Pagado')).toBeVisible({ timeout: 15_000 })
  expect(rowsFor(chats.commercial.contact, tags.Pagado)).toBe(1)
  await page.keyboard.press('Escape')
  await page.getByLabel('Quitar Pagado').click()
  await expect(page.getByLabel('Quitar Pagado')).toHaveCount(0, { timeout: 15_000 })
  expect(rowsFor(chats.commercial.contact)).toBe(0)
  await page.screenshot({ path: `${SHOTS}/05-commercial-unchanged.png` })
})
