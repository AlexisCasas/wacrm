// Synthetic orders for the packaging notice in a browser. Disposable Supabase only; runs after the shared synthetic seed (users, accounts, roles).
import '../logistics-tags-browser/seed.mjs'
import fs from 'node:fs'
import { execFileSync } from 'node:child_process'
import { createCipheriv, createHash, randomBytes, randomUUID } from 'node:crypto'

const seed = JSON.parse(fs.readFileSync('scripts/qa/logistics-tags-browser/seed.json', 'utf8'))
const db = process.env.DB_URL
if (!db || !/^postgresql:\/\/([^@/]*@)?(127\.0\.0\.1|localhost)[:/]/.test(db)) throw new Error('not disposable')
const sql = (s) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: s, encoding: 'utf8' }).trim()
const acc = seed.accountA
const sup = seed.users.sup.id

const iv = randomBytes(12)
const cipher = createCipheriv('aes-256-gcm', Buffer.alloc(32), iv)
const ct = cipher.update('qa-packaging-token', 'utf8', 'hex') + cipher.final('hex')
sql(`insert into public.whatsapp_config (user_id, account_id, phone_number_id, access_token, status)
  values ('${sup}', '${acc}', '990000000001', '${[iv.toString('hex'), ct, cipher.getAuthTag().toString('hex')].join(':')}', 'connected');
insert into public.message_templates (user_id, account_id, name, category, language, header_type, body_text, status)
  values ('${sup}', '${acc}', 'pedido_embalaje_foto', 'Utility', 'es', 'image',
  'Hola {{1}}, te compartimos una foto del embalaje de tu pedido de {{2}} con destino a {{3}}. Es solo para tu referencia; si tienes alguna consulta, respóndenos por este mismo chat.', 'APPROVED');`)

// The inbox lists the orders of a chat only with payments on; before the orders, so each one gets its financial row.
sql(`insert into public.order_payment_settings (account_id, order_payments_enabled) values ('${acc}', true)
  on conflict (account_id) do update set order_payments_enabled = true`)

let n = 0
const orders = {}
function order(key, customer, voucher) {
  n += 1
  const [contact, conversation, orderId] = [randomUUID(), randomUUID(), randomUUID()]
  const doc = randomUUID()
  sql(`insert into public.contacts (id, user_id, account_id, phone, name) values ('${contact}', '${sup}', '${acc}', '5199888000${n}', '${customer}');
    insert into public.conversations (id, user_id, account_id, contact_id) values ('${conversation}', '${sup}', '${acc}', '${contact}');
    insert into public.messages (conversation_id, sender_type, content_type, content_text) values ('${conversation}', 'customer', 'text', 'hola');
    insert into public.order_confirmations (id, account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      values ('${orderId}', '${acc}', '${conversation}', '${customer}', '900000000', 'Producto ${key}', 1, 10, 'Piura', 'Vendedor', 'Vendedor', 'pkn-e2e-${n}', 'held');
    select public.apply_order_confirmed_routing('${acc}', '${conversation}', NULL, 'QA', '${orderId}');
    insert into public.order_documents (id, account_id, order_id, kind, status, association, request_key, storage_path, original_filename, mime_type, size_bytes, content_hash, source, uploaded_by, version, reviewed_data, validated_by, validated_at)
      values ('${doc}', '${acc}', '${orderId}', 'voucher', '${voucher}', 'direct', 'pkn-v-${n}', 'account-${acc}/orders/${orderId}/vouchers/${doc}/voucher.pdf', 'voucher.pdf', 'application/pdf', 10,
        '${createHash('sha256').update(doc).digest('hex')}', 'upload', '${sup}', ${voucher === 'validated' ? `1, '{}'::jsonb, '${sup}', now()` : 'null, null, null, null'});`)
  orders[key] = { customer, orderId, conversation, doc }
  return orders[key]
}

// Created BEFORE the activation: one of the three-bar flow and one of the previous flow, already in packaging.
sql(`update public.order_logistics_settings set shalom_voucher_direct_from = null where account_id = '${acc}';
  insert into public.order_logistics_settings (account_id) values ('${acc}') on conflict (account_id) do nothing;`)
const oldPacking = order('antiguo-embalaje', 'Cliente Antiguo Embalaje', 'validated')
sql(`insert into public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, validated_by, packaging_started_at, packaging_started_by)
  values ('${oldPacking.orderId}', '${acc}', 'packing', '${oldPacking.doc}', now(), '${sup}', now(), '${sup}')`)
sql(`update public.order_logistics_settings set shalom_voucher_direct_from = now() - interval '1 day' where account_id = '${acc}'`)
order('antiguo-directo', 'Cliente Antiguo Directo', 'pending_review')

sql(`update public.order_logistics_settings set packaging_notice_enabled = true where account_id = '${acc}'`)

const review = order('revision', 'Cliente Voucher Revision', 'pending_review')
sql(`insert into public.order_logistics (order_id, account_id, status) values ('${review.orderId}', '${acc}', 'pending_voucher')`)
const valid = order('validado', 'Cliente Voucher Validado', 'validated')
sql(`insert into public.order_logistics (order_id, account_id, status, voucher_document_id, validated_at, validated_by)
  values ('${valid.orderId}', '${acc}', 'voucher_validated', '${valid.doc}', now(), '${sup}')`)

fs.writeFileSync('scripts/qa/packaging-notice-browser/seed.json', JSON.stringify({ orders }))
console.log('PKN_QA_SEED=PASS', Object.keys(orders))
