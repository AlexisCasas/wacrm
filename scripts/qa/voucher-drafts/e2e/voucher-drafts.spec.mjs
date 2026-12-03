// VOUCHER-DRAFTS-01 functional QA in a real browser against the real app + a disposable Supabase (synthetic data). Screenshots are the evidence to compare
// with the approved mockup. Run by .github/workflows/voucher-drafts-qa.yml.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import fs from 'node:fs'

const seed = JSON.parse(fs.readFileSync('scripts/qa/voucher-drafts/e2e/seed.json', 'utf8'))
const SHOTS = process.env.SHOTS ?? 'qa-screenshots'
fs.mkdirSync(SHOTS, { recursive: true })
const admin = createClient(process.env.NEXT_PUBLIC_SUPABASE_URL, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })

// valid 1x1 PNG (the server sniffs the real bytes); a different trailing comment per file gives a different content hash
const png = (tag) => Buffer.concat([Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c6360f8cfc0f00000030001015c9c6f940000000049454e44ae426082', 'hex'), Buffer.from(tag)])
const file = (name, tag) => ({ name, mimeType: 'image/png', buffer: png(tag) })

const docs = async () => (await admin.from('order_documents').select('id,status,original_filename,row_version').eq('order_id', seed.orderId).eq('kind', 'voucher').order('created_at')).data ?? []
const events = async () => (await admin.from('order_logistics_events').select('event_type').eq('order_id', seed.orderId).order('created_at')).data?.map((e) => e.event_type) ?? []

async function login(page, email) {
  await page.goto('/login')
  await page.locator('#email').fill(email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
}
async function openOrder(page) {
  await page.goto('/confirmed-orders')
  await page.getByText('Ver pedido', { exact: true }).first().click()
  await expect(page.getByRole('heading', { name: 'Voucher' })).toBeVisible({ timeout: 30_000 })
}

test.use({ viewport: { width: 1600, height: 950 }, colorScheme: 'dark', locale: 'es-PE' })
test.describe.configure({ mode: 'serial' })

test('logistics: save draft, reload, menu, cancel/confirm delete, send to review, no logistic side effects', async ({ page }) => {
  await login(page, seed.logiEmail)
  await openOrder(page)
  await page.screenshot({ path: `${SHOTS}/01-order-detail-no-vouchers.png` })

  // RF-01: pick -> preview dialog -> nothing is sent until "Guardar borrador"; cancel sends nothing
  await page.locator('input[type=file][aria-label="Guardar borrador"]').setInputFiles(file('document_draft_1.png', 'one'))
  const dialog = page.getByRole('dialog').last()
  await expect(dialog.getByText('document_draft_1.png')).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/02-save-draft-dialog-preview.png` })
  await dialog.getByRole('button', { name: 'Cancelar' }).click()
  await expect(page.getByRole('dialog')).toHaveCount(1)
  expect(await docs()).toHaveLength(0)

  await page.locator('input[type=file][aria-label="Guardar borrador"]').setInputFiles(file('document_draft_1.png', 'one'))
  await page.getByRole('dialog').last().getByRole('button', { name: 'Guardar borrador' }).click()
  await expect(page.getByText('Borrador', { exact: true }).first()).toBeVisible({ timeout: 20_000 })
  await expect(page.getByText(/El borrador no se envía/).first()).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/03-draft-saved-badge.png` })
  let rows = await docs()
  expect(rows.map((r) => r.status)).toEqual(['draft'])
  // a draft has NO logistic effect
  expect((await admin.from('order_logistics').select('status').eq('order_id', seed.orderId)).data).toHaveLength(0)

  // persists after a reload
  await page.reload()
  await page.getByText('Ver pedido', { exact: true }).first().click()
  await expect(page.getByText('Borrador', { exact: true }).first()).toBeVisible({ timeout: 30_000 })

  // menu (mockup): send to review / edit detail / delete
  await page.getByRole('button', { name: 'Más acciones' }).first().click()
  await expect(page.getByRole('menuitem', { name: 'Enviar a revisión' })).toBeVisible()
  await expect(page.getByRole('menuitem', { name: 'Editar detalle' })).toBeVisible()
  await expect(page.getByRole('menuitem', { name: 'Eliminar voucher' })).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/04-draft-menu.png` })

  // delete: confirmation first; cancel keeps it
  await page.getByRole('menuitem', { name: 'Eliminar voucher' }).click()
  const confirm = page.getByRole('dialog').last()
  await expect(confirm.getByText('¿Estás seguro de eliminar este voucher? Esta acción no se puede deshacer.')).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/05-delete-confirmation.png` })
  await confirm.getByRole('button', { name: 'Cancelar' }).click()
  expect((await docs()).map((r) => r.status)).toEqual(['draft'])

  // confirm: logical deletion, row kept, file kept, audited
  await page.getByRole('button', { name: 'Más acciones' }).first().click()
  await page.getByRole('menuitem', { name: 'Eliminar voucher' }).click()
  await page.getByRole('dialog').last().getByRole('button', { name: 'Eliminar', exact: true }).click()
  await expect(page.getByText('Borrador', { exact: true }).first()).toBeHidden({ timeout: 20_000 })
  rows = await docs()
  expect(rows.map((r) => r.status)).toEqual(['discarded'])
  const listed = await page.request.get(`/api/orders/logistics/documents?order_id=${seed.orderId}`)
  expect((await listed.json()).documents).toHaveLength(0)
  expect(await events()).toEqual(['voucher_draft_saved', 'voucher_draft_discarded'])

  // send to review: second draft -> "Enviar a revisión" -> En revisión (existing review flow, NOT validated)
  await page.locator('input[type=file][aria-label="Guardar borrador"]').setInputFiles(file('document_draft_2.png', 'two'))
  await page.getByRole('dialog').last().getByRole('button', { name: 'Guardar borrador' }).click()
  await expect(page.getByText('Borrador', { exact: true }).first()).toBeVisible({ timeout: 20_000 })
  await page.getByRole('button', { name: 'Más acciones' }).first().click()
  await page.getByRole('menuitem', { name: 'Enviar a revisión' }).click()
  await expect(page.getByText('En revisión', { exact: true }).first()).toBeVisible({ timeout: 20_000 })
  await page.screenshot({ path: `${SHOTS}/06-in-review.png` })
  rows = await docs()
  expect(rows.map((r) => r.status)).toEqual(['discarded', 'pending_review'])
  expect((await admin.from('order_logistics').select('status').eq('order_id', seed.orderId)).data).toHaveLength(0)
  // double send and delete-after-send are refused by the server
  const id = rows[1].id
  const again = await page.request.post(`/api/orders/logistics/documents/${id}/draft`, { data: { action: 'submit' } })
  expect((await again.json()).changed).toBe(false)
  const del = await page.request.post(`/api/orders/logistics/documents/${id}/draft`, { data: { action: 'discard' } })
  expect(del.status()).toBe(409)
  expect((await del.json()).error).toBe('not_draft')
  expect((await docs())[1].status).toBe('pending_review')
  expect(await events()).toEqual(['voucher_draft_saved', 'voucher_draft_discarded', 'voucher_draft_saved', 'voucher_draft_submitted'])
})

test('permissions: a commercial user cannot read, create, send or delete drafts (backend answers 403)', async ({ page }) => {
  await login(page, seed.commEmail)
  const get = await page.request.get(`/api/orders/logistics/documents?order_id=${seed.orderId}`)
  expect(get.status()).toBe(403)
  const doc = (await docs())[0]
  const post = await page.request.post(`/api/orders/logistics/documents/${doc.id}/draft`, { data: { action: 'discard' } })
  expect(post.status()).toBe(403)
  const up = await page.request.post('/api/orders/logistics/documents', { multipart: { file: file('x.png', 'x'), request_key: 'comm-try-1', order_id: seed.orderId, as_draft: 'true' } })
  expect(up.status()).toBe(403)
  expect((await docs()).map((r) => r.status)).toEqual(['discarded', 'pending_review'])
})

// INTEGRATION (drag & drop + drafts): dropping a file from the desktop is the EXISTING direct upload (never a draft) and coexists with the draft menu.
test('drag & drop: a dropped file uploads through the existing flow (review dialog opens), drafts keep working', async ({ page }) => {
  await login(page, seed.logiEmail)
  await openOrder(page)
  const before = (await docs()).length
  const bytes = Array.from(png('dnd'))
  const dt = await page.evaluateHandle((b) => {
    const d = new DataTransfer()
    d.items.add(new File([new Uint8Array(b)], 'document_dropped.png', { type: 'image/png' }))
    return d
  }, bytes)
  const zone = page.locator('[data-voucher-dropzone]')
  await zone.dispatchEvent('dragenter', { dataTransfer: dt })
  await expect(page.getByText('Suelta aquí para subir el voucher')).toBeVisible()
  await page.screenshot({ path: `${SHOTS}/07-drag-over-hint.png` })
  await zone.dispatchEvent('drop', { dataTransfer: dt })
  await expect(page.getByRole('dialog').getByText('Revisar voucher').first()).toBeVisible({ timeout: 20_000 })
  await page.screenshot({ path: `${SHOTS}/08-dropped-upload-review-dialog.png` })
  const rows = await docs()
  expect(rows).toHaveLength(before + 1)
  expect(rows.at(-1).status).toBe('pending_review')
  await page.keyboard.press('Escape')
  // the draft flow is still there next to it
  await expect(page.locator('input[type=file][aria-label="Guardar borrador"]')).toHaveCount(1)
  await page.screenshot({ path: `${SHOTS}/09-after-drop-with-draft-controls.png` })
})
