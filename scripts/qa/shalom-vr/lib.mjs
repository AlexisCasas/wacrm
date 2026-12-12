// SHALOM-VR QA-01 helpers. Synthetic data on the disposable loopback Supabase only (common.mjs refuses anything else).
import { expect } from '@playwright/test'
import { execFileSync } from 'node:child_process'
import { randomBytes, randomUUID } from 'node:crypto'
import { admin, seed, login, base } from '../olva-fix01/common.mjs'

export { admin, seed, base }
const dbUrl = process.env.QA_DB_URL
if (!dbUrl || !/@127\.0\.0\.1:/.test(dbUrl)) throw new Error('Expected the disposable loopback database')
export const sql = (query) => execFileSync('psql', [dbUrl, '-X', '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', query], { encoding: 'utf8' }).trim()
// DDL for failure injection: the logistics tables belong to supabase_admin, as in production.
export const sqlAdmin = (query) => execFileSync('psql', [dbUrl.replace('//postgres:', '//supabase_admin:'), '-X', '-v', 'ON_ERROR_STOP=1', '-qAt', '-c', query], { encoding: 'utf8' }).trim()
export const must = (r) => { if (r.error) throw new Error(JSON.stringify(r.error)); return r.data }

const run = randomBytes(3).toString('hex')
let seq = Math.floor(Math.random() * 1000)
export const next = () => (seq += 1)
export const key = (p) => `vr-${run}-${p}-${next()}`
export const guide = () => ({ number: `7${String(Date.now()).slice(-6)}${String(next() % 100).padStart(2, '0')}`, code: 'QAVR' })
export const jpeg = (label) => Buffer.concat([Buffer.from('ffd8ffe000104a46494600010100000100010000', 'hex'), Buffer.from(`${label}-${randomBytes(8).toString('hex')}`), Buffer.from('ffd9', 'hex')])

/** A fresh user of the QA account with its own browser session (also keeps the per-user rate limits out of the way). */
export async function actor(browser, role) {
  const email = `vr-${run}-${role}-${next()}@example.invalid`
  const { data, error } = await admin.auth.admin.createUser({ email, password: seed.password, email_confirm: true })
  if (error) throw error
  const id = data.user.id
  must(await admin.from('profiles').update({ account_id: seed.account, account_role: role === 'viewer' ? 'viewer' : 'agent' }).eq('user_id', id))
  must(await admin.from('profiles').update({ operational_role: role === 'viewer' ? 'logistics' : role }).eq('user_id', id))
  const context = await browser.newContext({ baseURL: 'http://127.0.0.1:3100', locale: 'es-PE', viewport: { width: 1600, height: 1400 } })
  const page = await context.newPage()
  await login(page, email)
  return { id, page, context }
}

export async function accountSetup({ replacement = true, destination = true } = {}) {
  must(await admin.from('order_payment_settings').upsert({ account_id: seed.account, order_payments_enabled: true, activated_at: '2020-01-01T00:00:00Z', balance_trusted_since: '2000-01-01T00:00:00Z' }))
  const existing = must(await admin.from('message_templates').select('id').eq('account_id', seed.account).eq('name', 'qa_voucher'))
  if (!existing.length) must(await admin.from('message_templates').insert({ account_id: seed.account, user_id: seed.sup, name: 'qa_voucher', language: 'es', status: 'APPROVED', header_type: 'image', category: 'Utility', body_text: 'Hola {{1}}, {{2}}, destino {{3}}' }))
  must(await admin.from('order_logistics_settings').update({
    voucher_customer_template_name: 'qa_voucher', voucher_customer_template_language: 'es', shalom_voucher_direct_from: null,
    ...(replacement === null ? {} : { shalom_voucher_replacement_enabled: replacement, shalom_voucher_destination_change_enabled: destination }),
  }).eq('account_id', seed.account))
  must(await admin.from('whatsapp_config').update({ status: 'connected' }).eq('account_id', seed.account))
}

export async function mkOrder(name, { direct = false } = {}) {
  must(await admin.from('order_logistics_settings').update({ shalom_voucher_direct_from: direct ? new Date(Date.now() - 60_000).toISOString() : null }).eq('account_id', seed.account))
  const phone = `519${String(Date.now()).slice(-6)}${String(next() % 100).padStart(2, '0')}`
  const c = must(await admin.from('contacts').insert({ account_id: seed.account, user_id: seed.sup, phone, name }).select('id').single())
  const cv = must(await admin.from('conversations').insert({ account_id: seed.account, user_id: seed.sup, contact_id: c.id }).select('id').single())
  must(await admin.from('conversation_routing').insert({ conversation_id: cv.id, account_id: seed.account, stage: 'logistics', version: 1 }))
  const o = must(await admin.from('order_confirmations').insert({
    account_id: seed.account, conversation_id: cv.id, contact_id: c.id, customer_name: name, phone, product: 'Producto sintético',
    quantity: 1, price: 99, destination: 'Lima', seller_name: 'QA', confirmed_by_name: 'QA', request_key: key('order'), delivery_status: 'held',
  }).select('id').single())
  must(await admin.from('order_financials').upsert({ order_id: o.id, account_id: seed.account }))
  return o.id
}

/** V1 through the real upload + review routes; the DNI lives on the voucher, not on the order (the usual production case). */
export async function validateV1(page, orderId) {
  const g = guide()
  const bytes = jpeg('v1')
  const up = await page.request.post('/api/orders/logistics/documents', { multipart: { request_key: key('v1'), order_id: orderId, file: { name: 'voucher-v1.jpg', mimeType: 'image/jpeg', buffer: bytes } } })
  expect(up.status(), await up.text()).toBeLessThan(300)
  const docId = (await up.json()).document.id
  const v = await page.request.post(`/api/orders/logistics/documents/${docId}/review`, { data: { action: 'validate', reviewed_data: { dni: '12345678', shalom_number: g.number, shalom_code: g.code, destination: 'Lima' } } })
  expect(v.status(), await v.text()).toBe(200)
  return { docId, bytes, ...g }
}

export const vr = (orderId) => `${base(orderId)}/voucher-replacement`
export const sendVoucher = (page, orderId) => page.request.post(`${base(orderId)}/customer-templates`, { data: { action: 'send_voucher' } })
export const stage = (page, orderId, { reason = 'not_found', bytes = jpeg('v2'), requestKey = key('stage'), name = 'voucher-v2.jpg', mimeType = 'image/jpeg' } = {}) =>
  page.request.post(vr(orderId), { multipart: { reason, request_key: requestKey, file: { name, mimeType, buffer: bytes } } })
export const action = (page, orderId, candidateId, data) => page.request.post(`${vr(orderId)}/${candidateId}`, { data })
export async function preview(page, orderId) {
  const r = await page.request.get(vr(orderId))
  expect(r.status(), await r.text()).toBe(200)
  return r.json()
}
export const review = (page, orderId, candidateId, { number, code, destination = 'Lima', dni = '12345678', version = 1 }) =>
  action(page, orderId, candidateId, { action: 'review', number, code, destination, dni, expected_version: version })
export const authorizeRecipient = async (page, orderId, candidateId, extra = {}, override) =>
  action(page, orderId, candidateId, { action: 'authorize_recipient', ...(override ?? await versions(page, orderId, candidateId)), reason: 'Cliente pide que recoja un familiar', customer_confirmed: true, ...extra })

export async function versions(page, orderId, candidateId) {
  const p = await preview(page, orderId)
  return { candidate_version: p.candidates.find((c) => c.id === candidateId).row_version, logistics_version: p.logistics_version, shipment_version: p.shipment_version }
}
export const activate = async (page, orderId, candidateId, override) =>
  action(page, orderId, candidateId, { action: 'activate', ...(override ?? await versions(page, orderId, candidateId)) })
export const authorizeDestination = async (page, orderId, candidateId, extra = {}, override) =>
  action(page, orderId, candidateId, { action: 'authorize_destination', ...(override ?? await versions(page, orderId, candidateId)), reason: 'Cliente pidió otra agencia por teléfono', customer_confirmed: true, ...extra })

/** Stage + manual review; returns the candidate and the new guide. */
export async function candidate(page, orderId, { reason = 'not_found', destination = 'Lima', dni = '12345678', label = 'v2', g = guide() } = {}) {
  const bytes = jpeg(label)
  const s = await stage(page, orderId, { reason, bytes, name: `voucher-${label}.jpg` })
  expect(s.status(), await s.text()).toBe(201)
  const id = (await s.json()).candidate.id
  const r = await review(page, orderId, id, { ...g, destination, dni })
  expect(r.status(), await r.text()).toBe(200)
  return { id, bytes, ...g }
}

export const snapshot = (orderId) => JSON.parse(sql(`select jsonb_build_object(
  'order',(select to_jsonb(o) - 'updated_at' from public.order_confirmations o where o.id='${orderId}'),
  'logistics',(select to_jsonb(l) - 'updated_at' from public.order_logistics l where l.order_id='${orderId}'),
  'documents',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'status',status,'version',version) order by version,id),'[]'::jsonb) from public.order_documents where order_id='${orderId}'),
  'shipment',(select jsonb_build_object('number',tracking_number,'code',tracking_code,'iv',identifier_version,'status',logistic_status,'state',tracking_state) from public.order_shipments where order_id='${orderId}'),
  'financials',(select to_jsonb(f) - 'updated_at' from public.order_financials f where f.order_id='${orderId}'),
  'payments',(select count(*) from public.order_payments where order_id='${orderId}'),
  'edits',(select count(*) from public.order_edits where order_id='${orderId}'),
  'activations',(select count(*) from public.order_voucher_replacement_activations where order_id='${orderId}'),
  'authorizations',(select count(*) from public.order_voucher_destination_authorizations where order_id='${orderId}'),
  'recipient_authorizations',(select count(*) from public.order_voucher_recipient_authorizations where order_id='${orderId}'),
  'dispatches',(select coalesce(jsonb_agg(jsonb_build_object('doc',voucher_document_id,'kind',kind,'status',status) order by created_at,id),'[]'::jsonb) from public.order_customer_template_dispatches where order_id='${orderId}'))`))

export const evidence = (testInfo, name, value) => testInfo.attach(name, { body: JSON.stringify(value, null, 2), contentType: 'application/json' })
export const anonymousId = () => randomUUID()
