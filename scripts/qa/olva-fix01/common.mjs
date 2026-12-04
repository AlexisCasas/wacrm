import { expect } from '@playwright/test'
import { createClient } from '@supabase/supabase-js'
import { readFileSync, writeFileSync, existsSync } from 'node:fs'
import { createHash } from 'node:crypto'

export const url = process.env.NEXT_PUBLIC_SUPABASE_URL
if (!url || !/^http:\/\/(127\.0\.0\.1|localhost)[:/]/.test(url)) throw new Error('Expected loopback Supabase')
export const admin = createClient(url, process.env.SUPABASE_SERVICE_ROLE_KEY, { auth: { persistSession: false } })
export const seed = JSON.parse(readFileSync('scripts/qa/olva-fix01/seed.json', 'utf8'))
export const sha256 = (buf) => createHash('sha256').update(buf).digest('hex')
export const png = Buffer.from('89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c6360f8cfc0f00000030001015c9c6f940000000049454e44ae426082', 'hex')
export const jpeg = Buffer.concat([Buffer.from('ffd8ffe000104a46494600010100000100010000ffd9', 'hex'), Buffer.from('qa-photo-two')])
export const jpegOld = Buffer.concat([Buffer.from('ffd8ffe000104a46494600010100000100010000ffd9', 'hex'), Buffer.from('qa-photo-one')])
export const setMode = (mode) => writeFileSync(process.env.META_MOCK_CONTROL, JSON.stringify({ mode }))
export function metaCalls() {
  const f = process.env.META_MOCK_LOG
  if (!existsSync(f)) return []
  return readFileSync(f, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.t === 'meta')
}
export function blockedCalls() {
  const f = process.env.META_MOCK_LOG
  if (!existsSync(f)) return []
  return readFileSync(f, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l)).filter((r) => r.t === 'blocked')
}
export async function login(page, email) {
  await page.goto('/login')
  await page.locator('#email').fill(email)
  await page.locator('#password').fill(seed.password)
  await page.locator('button[type=submit]').click()
  await page.waitForURL((u) => !u.pathname.startsWith('/login'), { timeout: 30_000 })
}
export const base = (orderId) => `/api/orders/logistics/orders/${orderId}`
export async function configureManual(page, orderId, agency = 'Olva QA') {
  const r = await page.request.post(`${base(orderId)}/tracking-mode/configure`, { data: { tracking_mode: 'manual', manual_agency_name: agency } })
  expect(r.status(), await r.text()).toBe(200)
}
export async function uploadReceipt(page, orderId, key) {
  const r = await page.request.post(`${base(orderId)}/manual-carrier-documents`, {
    multipart: { request_key: key, file: { name: 'boleta.png', mimeType: 'image/png', buffer: png } } })
  expect(r.status(), await r.text()).toBeLessThan(300)
  return (await r.json()).document.id
}
export async function uploadPhoto(page, orderId, key, buffer, name = 'foto.jpg', mimeType = 'image/jpeg') {
  return page.request.post(`${base(orderId)}/manual-packaging/evidence`, { multipart: { request_key: key, file: { name, mimeType, buffer } } })
}
