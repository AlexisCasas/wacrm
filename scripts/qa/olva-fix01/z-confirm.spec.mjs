// QA only (PR #301): real browser + Next.js + Auth + RLS + Storage + PostgreSQL, WhatsApp recorded by meta-mock.cjs.
// The server SEND flag is ON on purpose: even with sending allowed, confirming must not reach Meta.
import { test, expect } from '@playwright/test'
import { admin, seed, login, base, jpeg, metaCalls, blockedCalls, setMode, configureManual, uploadReceipt, uploadPhoto } from './common.mjs'

test.describe.configure({ mode: 'serial' })
const status = async (o) => (await admin.from('order_manual_carrier_packaging').select('status').eq('order_id', o).maybeSingle()).data?.status
const count = async (table, column, value) => (await admin.from(table).select('*', { count: 'exact', head: true }).eq(column, value)).count

async function noWhatsApp(order, conversation) {
  expect(metaCalls()).toHaveLength(0)
  expect(blockedCalls()).toHaveLength(0)
  expect(await count('order_manual_packaging_dispatches', 'order_id', order)).toBe(0)
  expect(await count('messages', 'conversation_id', conversation)).toBe(0)
}

for (const [role, key, name] of [['sup', 'A', 'Olva Foto'], ['logi', 'B', 'Olva Falla']]) {
  test(`${role}: photo required, Confirmar embalaje -> Procesado -> Finalizado, zero WhatsApp`, async ({ page }) => {
    const { order, conversation } = seed[key]
    setMode('ok')
    await login(page, seed.emails[role])
    await configureManual(page, order).catch(() => {})
    const receipt = await uploadReceipt(page, order, `confirm-receipt-${key}`)
    const start = await page.request.post(`${base(order)}/manual-packaging/start`, { data: { receipt_document_id: receipt } })
    expect(start.status(), await start.text()).toBe(200)

    await page.goto('/confirmed-orders')
    await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
    const drawer = page.getByRole('dialog', { name: /detalle/i })
    const confirm = drawer.getByRole('button', { name: 'Confirmar embalaje' })
    await expect(confirm).toBeDisabled()
    await expect(drawer.getByRole('button', { name: 'Enviar plantilla de embalaje' })).toHaveCount(0)
    const noPhoto = await page.request.post(`${base(order)}/manual-packaging/confirm`, { data: { request_key: `confirm-nophoto-${key}-000` } })
    expect(noPhoto.status()).toBe(400)
    expect(await status(order)).toBe('packing')

    const up = await uploadPhoto(page, order, `confirm-photo-${key}`, jpeg)
    expect(up.status()).toBe(201)
    await page.reload()
    await page.getByRole('button', { name: `Ver el pedido de ${name}` }).click()
    await expect(confirm).toBeEnabled()
    page.once('dialog', (d) => d.accept())
    await confirm.click()
    await expect(drawer.getByText(/Pedido Procesado/)).toBeVisible()
    expect(await status(order)).toBe('processed')
    expect(await count('order_manual_packaging_confirmations', 'order_id', order)).toBe(1)
    await noWhatsApp(order, conversation)

    page.once('dialog', (d) => d.accept())
    await drawer.getByRole('button', { name: 'Finalizar pedido manual' }).click()
    await expect(drawer.getByText('Finalizado', { exact: true }).last()).toBeVisible()
    expect(await status(order)).toBe('finalized')
    await noWhatsApp(order, conversation)
  })
}

test('commercial and another account are refused', async ({ page, browser }) => {
  const { data: ev } = await admin.from('order_manual_packaging_evidence').select('id').eq('order_id', seed.A.order).limit(1).single()
  for (const email of [seed.emails.comm, seed.emails.out]) {
    const ctx = await browser.newContext()
    const p = await ctx.newPage()
    await login(p, email)
    const r = await p.request.post(`${base(seed.A.order)}/manual-packaging/confirm`, { data: { request_key: 'confirm-intruder-000001', evidence_id: ev.id } })
    expect([403, 404]).toContain(r.status())
    const f = await p.request.post(`${base(seed.A.order)}/manual-status`, { data: { action: 'reopen', reason: 'x' } })
    expect([403, 404, 409]).toContain(f.status())
    await ctx.close()
  }
  expect(await status(seed.A.order)).toBe('finalized')
  expect(metaCalls()).toHaveLength(0)
})
