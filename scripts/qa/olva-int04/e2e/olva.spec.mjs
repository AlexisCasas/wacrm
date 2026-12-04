// Real browser, application, authentication, Storage and a disposable local database.
// The template transport is simulated through its database ledger; no external message is sent.
import { test, expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { readFileSync } from 'node:fs'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL
if (!url || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('Expected loopback Supabase')
const admin = createClient(url, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })
const seed = JSON.parse(readFileSync('scripts/qa/olva-int04/e2e/seed.json', 'utf8'))
const file = { name: 'olva-qa.png', mimeType: 'image/png', buffer: Buffer.from(
  '89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c6360f8cfc0f00000030001015c9c6f940000000049454e44ae426082', 'hex') }

async function login(page, email) {
  await page.goto('/login')
  await page.locator('#email').fill(email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
}
async function rpc(name, params) {
  const { data, error } = await admin.rpc(name, params)
  expect(error, `RPC ${name}`).toBeNull()
  expect(data.ok, `RPC ${name}: ${JSON.stringify(data)}`).toBe(true)
  return data
}
async function count(table, order) {
  const { count: n, error } = await admin.from(table).select('*', { count: 'exact', head: true }).eq('order_id', order)
  expect(error).toBeNull()
  return n
}

test.describe.configure({ mode: 'serial' })

test('manual agency: selection, receipt, packing, finalize, reopen and Shalom separation', async ({ page }) => {
  await login(page, seed.supervisorEmail)
  const shalom = await page.request.get(`/api/orders/logistics/orders/${seed.shalom}/tracking-mode`)
  expect(shalom.status()).toBe(200)
  expect((await shalom.json()).tracking_mode).toBe('shalom')

  await page.goto('/confirmed-orders')
  const row = page.locator('tr').filter({ hasText: 'Olva Sintético' })
  await row.getByText('Ver pedido', { exact: true }).click()
  const drawer = page.getByRole('dialog', { name: /detalle/i })
  await expect(drawer.getByText('Tipo de seguimiento')).toBeVisible()
  await expect(drawer.getByText('Tipo de seguimiento')).toHaveCount(1)
  await drawer.getByLabel('Otras agencias — Seguimiento manual').check()
  await drawer.getByLabel('Nombre de la agencia').fill('Olva QA')
  page.once('dialog', (dialog) => dialog.accept())
  await drawer.getByRole('button', { name: 'Guardar modalidad' }).click()
  await expect(drawer.getByRole('heading', { name: /Otras agencias — Olva QA/ })).toBeVisible()
  await expect(drawer.getByRole('heading', { name: 'Voucher' })).toHaveCount(0)

  const pending = await page.request.get('/api/orders/logistics/manual-pending?limit=20')
  expect(pending.status()).toBe(200)
  expect((await pending.json()).orders.map((order) => order.id)).toContain(seed.manual)
  await drawer.locator('input[type=file]').setInputFiles(file)
  await drawer.getByRole('button', { name: 'Registrar boleta' }).click()
  await expect(drawer.getByText('olva-qa.png')).toBeVisible()
  const { data: documents, error: docError } = await admin.from('order_manual_carrier_documents')
    .select('id').eq('order_id', seed.manual)
  expect(docError).toBeNull()
  expect(documents).toHaveLength(1)
  await drawer.getByLabel('Boleta logística').selectOption(documents[0].id)
  page.once('dialog', (dialog) => dialog.accept())
  await drawer.getByRole('button', { name: 'Iniciar embalaje manual' }).click()
  await expect(drawer.getByText('En embalaje')).toBeVisible()

  // Exercise actual ledger RPCs with a synthetic sent result in the temporary database.
  const common = { p_account: seed.account, p_actor: seed.supervisor }
  const claim = await rpc('claim_manual_packaging_dispatch', {
    ...common, p_order: seed.manual, p_request_key: 'olva-int04-dispatch',
    p_template_name: 'embalaje_general', p_template_language: 'es',
  })
  await rpc('mark_manual_packaging_dispatch_sending', { ...common, p_dispatch: claim.dispatch_id })
  await rpc('finish_manual_packaging_dispatch', {
    ...common, p_dispatch: claim.dispatch_id, p_outcome: 'sent',
    p_wamid: 'wamid.olva.synthetic', p_message_row_id: null, p_error_code: null,
  })
  await page.reload()
  await page.locator('tr').filter({ hasText: 'Olva Sintético' }).getByText('Ver pedido', { exact: true }).click()
  const reopenedDrawer = page.getByRole('dialog', { name: /detalle/i })
  await expect(reopenedDrawer.getByText('Procesado', { exact: true }).last()).toBeVisible()
  page.once('dialog', (dialog) => dialog.accept())
  await reopenedDrawer.getByRole('button', { name: 'Finalizar pedido manual' }).click()
  await expect(reopenedDrawer.getByText('Finalizado', { exact: true }).last()).toBeVisible()
  const after = await page.request.get('/api/orders/logistics/manual-pending?limit=20')
  expect((await after.json()).orders.map((order) => order.id)).not.toContain(seed.manual)
  await reopenedDrawer.getByLabel('Motivo de reapertura (supervisor)').fill('Revisión sintética')
  page.once('dialog', (dialog) => dialog.accept())
  await reopenedDrawer.getByRole('button', { name: 'Reabrir a Procesado' }).click()
  await expect(reopenedDrawer.getByText('Procesado', { exact: true }).last()).toBeVisible()
  expect(await count('order_shipments', seed.manual)).toBe(0)
  expect(await count('order_shipments', seed.shalom)).toBe(0)
  const { data: modes } = await admin.from('order_tracking_modes').select('order_id').eq('order_id', seed.shalom)
  expect(modes).toHaveLength(0)
})

test('commercial and another account cannot access or change manual logistics', async ({ browser }) => {
  for (const email of [seed.commercialEmail, seed.outsideEmail]) {
    const context = await browser.newContext()
    const page = await context.newPage()
    await login(page, email)
    const base = `/api/orders/logistics/orders/${seed.manual}`
    const read = await page.request.get(`${base}/tracking-mode`)
    expect([403, 404]).toContain(read.status())
    const edit = await page.request.post(`${base}/tracking-mode/configure`, {
      data: { tracking_mode: 'manual', manual_agency_name: 'Cambio no autorizado' },
    })
    expect([403, 404]).toContain(edit.status())
    const status = await page.request.post(`${base}/manual-status`, { data: { action: 'finalize' } })
    expect([403, 404]).toContain(status.status())
    await context.close()
  }
})
