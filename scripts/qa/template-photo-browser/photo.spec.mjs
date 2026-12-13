import { test, expect } from '@playwright/test'
import fs from 'node:fs'
import { execFileSync } from 'node:child_process'
const seed = JSON.parse(fs.readFileSync('scripts/qa/logistics-tags-browser/seed.json', 'utf8'))
const db = process.env.DB_URL
if (!db || !/^postgresql:\/\/([^@/]*@)?(127\.0\.0\.1|localhost)[:/]/.test(db)) throw new Error('not disposable')
const sql = (s) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: s, encoding: 'utf8' }).trim()
const log = () => fs.existsSync(process.env.TPL_IMG_QA_LOG) ? fs.readFileSync(process.env.TPL_IMG_QA_LOG, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : []
const SHOTS = 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
test.use({ viewport: { width: 1600, height: 950 }, locale: 'es-PE', acceptDownloads: true })
test.describe.configure({ mode: 'serial' })
async function openChat(page, customer) {
  await page.getByRole('button').filter({ hasText: customer }).first().click()
  await expect(page.getByTitle('Enviar plantilla')).toBeVisible({ timeout: 30000 })
}
async function login(page, who, customer) {
  await page.route('**/*', route => {
    const url = new URL(route.request().url())
    return ['127.0.0.1','localhost'].includes(url.hostname) ? route.continue() : route.abort()
  })
  await page.goto('/login')
  await page.locator('#email').fill(seed.users[who].email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL(u => !u.pathname.startsWith('/login'), { timeout: 30000 })
  await page.goto('/inbox')
  await openChat(page, customer)
}
const png = async page => Buffer.from(await page.evaluate(() => {
  const canvas = document.createElement('canvas')
  canvas.width = 96; canvas.height = 64
  const ctx = canvas.getContext('2d')
  ctx.fillStyle = '#168d62'; ctx.fillRect(0,0,96,64)
  return canvas.toDataURL('image/png').split(',')[1]
}), 'base64')
for (const [who, customer, chat] of [['logi','Cliente Logistica Uno','logistics'], ['comm','Cliente Comercial Uno','commercial']]) {
  test(who + ': select, send once, persist, reload, zoom and download', async ({ page }) => {
    await login(page, who, customer)
    const before = log().length
    const bytes = await png(page)
    await page.getByTitle('Enviar plantilla').click()
    await page.getByRole('button').filter({ hasText: 'foto_derivacion_pedido' }).click()
    const picker = page.getByRole('dialog')
    const send = picker.getByRole('button', { name: 'Enviar plantilla', exact: true })
    await expect(send).toBeDisabled()
    await picker.getByTestId('template-photo-input').setInputFiles({ name: who + '-evidence.png', mimeType: 'image/png', buffer: bytes })
    await expect(picker.getByAltText('Vista previa de la fotografía')).toBeVisible()
    await expect(send).toBeEnabled()
    const response = page.waitForResponse(r => r.url().endsWith('/api/whatsapp/send') && r.request().method() === 'POST')
    await send.click()
    const result = await response
    expect(result.status(), await result.text()).toBe(200)
    const payload = await result.json()
    const body = result.request().postDataJSON()
    const url = body.template_message_params.headerMediaUrl
    expect(url).toContain('/template-headers/')
    expect(log()).toHaveLength(before + 1)
    expect(log().at(-1)).toMatchObject({ name: 'foto_derivacion_pedido', link: url })
    const row = JSON.parse(sql(`select row_to_json(m) from public.messages m where id = '${payload.message_id}'`))
    expect(row).toMatchObject({ conversation_id: seed.chats[chat].conversation, content_type: 'template', template_name: 'foto_derivacion_pedido', content_text: 'QA evidencia de pedido', media_url: url, status: 'sent' })
    const image = page.getByRole('button', { name: 'Ver imagen', exact: true })
    await expect(image).toBeVisible()
    await expect.poll(() => image.locator('img').evaluate(el => el.naturalWidth)).toBe(96)
    await page.reload()
    await openChat(page, customer)
    await expect(image).toBeVisible()
    await expect.poll(() => image.locator('img').evaluate(el => el.naturalWidth)).toBe(96)
    await page.screenshot({ path: SHOTS + '/' + who + '-history.png' })
    await image.click()
    const viewer = page.getByRole('dialog')
    await expect(viewer.getByRole('img')).toBeVisible()
    await viewer.getByRole('button', { name: 'Ampliar a tamaño completo' }).click()
    await expect(viewer.getByRole('button', { name: 'Ajustar a pantalla' })).toBeVisible()
    const downloading = page.waitForEvent('download')
    await viewer.getByRole('button', { name: 'Descargar', exact: true }).click()
    const download = await downloading
    expect(fs.readFileSync(await download.path())).toEqual(bytes)
    await page.screenshot({ path: SHOTS + '/' + who + '-viewer.png' })
    await page.keyboard.press('Escape')
    await expect(viewer).toHaveCount(0)
    expect(log()).toHaveLength(before + 1)
  })
}
test('text template remains text-only', async ({ page }) => {
  await login(page, 'comm', 'Cliente Comercial Uno')
  const before = log().length
  await page.getByTitle('Enviar plantilla').click()
  const response = page.waitForResponse(r => r.url().endsWith('/api/whatsapp/send') && r.request().method() === 'POST')
  await page.getByRole('button').filter({ hasText: 'qa_solo_texto' }).click()
  const result = await response
  expect(result.status(), await result.text()).toBe(200)
  const payload = await result.json()
  const row = JSON.parse(sql(`select row_to_json(m) from public.messages m where id = '${payload.message_id}'`))
  expect(row).toMatchObject({ content_type: 'template', template_name: 'qa_solo_texto', media_url: null })
  expect(log()).toHaveLength(before + 1)
  await page.reload()
  await openChat(page, 'Cliente Comercial Uno')
  await expect(page.getByText('QA mensaje sin foto', { exact: true }).first()).toBeVisible()
  await expect(page.getByRole('button', { name: 'Ver imagen', exact: true })).toHaveCount(1)
})


test('missing and foreign-account photos are rejected before Meta and no message is written', async ({ page }) => {
  await login(page, 'logi', 'Cliente Logistica Uno')
  const before = log().length
  const conversation = seed.chats.logistics.conversation
  const count = () => Number(sql(`select count(*) from public.messages where conversation_id = '${conversation}'`))
  const original = count()
  const results = await page.evaluate(async ({ conversation, foreign }) => {
    const results = []
    for (const params of [{ body: [] }, { body: [], headerMediaUrl: foreign }]) {
      const res = await fetch('/api/whatsapp/send', {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          conversation_id: conversation, message_type: 'template',
          template_name: 'foto_derivacion_pedido', template_language: 'es',
          template_message_params: params,
        }),
      })
      results.push(res.status)
    }
    return results
  }, { conversation, foreign: 'https://127.0.0.1:54329/storage/v1/object/public/chat-media/account-' + seed.accountB + '/template-headers/other.png' })
  expect(results).toEqual([400, 400])
  expect(log()).toHaveLength(before)
  expect(count()).toBe(original)
})

test('gallery moves between a normal image and a persisted template photo', async ({ page }) => {
  const conversation = seed.chats.logistics.conversation
  const photo = JSON.parse(sql(`select row_to_json(m) from public.messages m where conversation_id = '${conversation}' and template_name = 'foto_derivacion_pedido' limit 1`))
  // Synthetic ordinary attachment for navigation only, using existing local bytes.
  sql(`insert into public.messages (conversation_id, sender_type, content_type, media_url, content_text, created_at)
  values ('${conversation}', 'customer', 'image', '${photo.media_url}', 'QA imagen convencional', now() - interval '1 day')`)
  await login(page, 'logi', 'Cliente Logistica Uno')
  const images = page.getByRole('button', { name: 'Ver imagen', exact: true })
  await expect(images).toHaveCount(2)
  await images.last().click()
  const viewer = page.getByRole('dialog')
  await expect(viewer.getByText('QA evidencia de pedido', { exact: true })).toBeVisible()
  await viewer.getByRole('button', { name: 'Anterior', exact: true }).click()
  await expect(viewer.getByText('QA imagen convencional', { exact: true })).toBeVisible()
  await viewer.getByRole('button', { name: 'Siguiente', exact: true }).click()
  await expect(viewer.getByText('QA evidencia de pedido', { exact: true })).toBeVisible()
  await page.screenshot({ path: SHOTS + '/mixed-gallery.png' })
})
