// Fase 3 · F3-02B END TO END against a DISPOSABLE Supabase (GitHub Actions only; skipped everywhere else): real SQL, real services and the
// real queries of the screen; only WhatsApp is simulated. Nothing reaches Meta. Run by .github/workflows/f3-browser-qa.yml.
import { execFileSync } from 'node:child_process'

import { createClient, type SupabaseClient } from '@supabase/supabase-js'
import { beforeAll, describe, expect, it, vi } from 'vitest'

import { dispatchPickupNotices } from './dispatcher'
import { preparePickupNotices, readNoticeHistory, readPickupNotices } from './service'

const url = process.env.NEXT_PUBLIC_SUPABASE_URL ?? ''
const db = process.env.DB_URL ?? ''
const loopback = /^(http|postgresql):\/\/([^@/]*@)?(127\.0\.0\.1|localhost)[:/]/
const RUN = process.env.F3_NOTICES_E2E === '1' && loopback.test(url) && loopback.test(db)

const sql = (text: string) => execFileSync('psql', [db, '-X', '-q', '-t', '-A', '-v', 'ON_ERROR_STOP=1'], { input: text, encoding: 'utf8' }).trim()
const ON = { F3_PICKUP_NOTICES_SEND_ENABLED: 'true' }

describe.skipIf(!RUN)('pickup reminder, from arrival to Meta status (simulated WhatsApp)', () => {
  let admin: SupabaseClient
  let ctx: Parameters<typeof readPickupNotices>[0]
  let accountId = ''
  let conversationId = ''
  const sendMessage = vi.fn()

  beforeAll(async () => {
    admin = createClient(url, process.env.SUPABASE_SERVICE_ROLE_KEY!, { auth: { persistSession: false } })
    const email = 'f3-notices-e2e@example.invalid'
    const password = 'Qa-synthetic-Passw0rd!'
    const created = await admin.auth.admin.createUser({ email, password, email_confirm: true })
    if (created.error) throw created.error
    const userId = created.data.user.id
    accountId = sql(`select account_id from public.profiles where user_id = '${userId}'`)
    sql(`update public.profiles set operational_role = 'supervisor' where user_id = '${userId}';
      insert into public.order_integration_settings (account_id, confirm_enabled, logistics_mvp_enabled) values ('${accountId}', true, true)
        on conflict (account_id) do update set logistics_mvp_enabled = true;
      insert into public.order_shipment_settings (account_id, shalom_tracking_enabled) values ('${accountId}', true)
        on conflict (account_id) do update set shalom_tracking_enabled = true;
      insert into public.shalom_pickup_notice_settings (account_id, enabled, send_enabled, notify_from) values ('${accountId}', true, true, '2020-01-01');
      insert into public.message_templates (user_id, account_id, name, language, category, body_text, status)
        values ('${userId}', '${accountId}', 'qa_e2e_recojo', 'es', 'Utility', 'Hola {{1}}, tu {{2}} espera en {{3}}.', 'APPROVED');
      insert into public.shalom_pickup_notice_policies (account_id, kind, decision, template_name, template_language, template_params)
        values ('${accountId}', 'd12_customer', 'approved', 'qa_e2e_recojo', 'es', '["customer_name","product","destination"]')`)
    conversationId = sql(`
      with c as (insert into public.contacts (user_id, account_id, phone, name) values ('${userId}', '${accountId}', '51999000111', 'Cliente E2E') returning id)
      insert into public.conversations (user_id, account_id, contact_id) select '${userId}', '${accountId}', id from c returning id`)
    const orderId = sql(`insert into public.order_confirmations (account_id, conversation_id, customer_name, phone, product, quantity, price, destination, seller_name, confirmed_by_name, request_key, delivery_status)
      values ('${accountId}', '${conversationId}', 'Cliente E2E', '900000111', 'Producto sintetico', 1, 50, 'Agencia sintetica', 'V', 'V', 'f3-notices-e2e', 'held') returning id`)
    // the arrival goes through the real poll function, as the provider's local date
    sql(`insert into public.order_shipments (order_id, account_id, tracking_number, tracking_code, created_by) values ('${orderId}', '${accountId}', '66554433', 'QA12', '${userId}');
      select public.apply_shipment_poll('${accountId}', '${orderId}', null, 1, now() - interval '2 seconds', now() - interval '2 seconds', 'cron', 'ok', 200, 10, 'at_destination',
        jsonb_build_object('destino_fecha', ((now() at time zone 'America/Lima')::date - 12)::text),
        'h', ((now() at time zone 'America/Lima')::date - 12)::timestamp at time zone 'UTC', null, false, null, now())`)

    const session = createClient(url, process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY!, { auth: { persistSession: false } })
    const signed = await session.auth.signInWithPassword({ email, password })
    if (signed.error) throw signed.error
    ctx = { supabase: session, userId, accountId, role: 'owner' } as unknown as typeof ctx

    sendMessage.mockImplementation(async () => {
      // what the real send core persists, without calling Meta
      const row = await admin.from('messages').insert({ conversation_id: conversationId, sender_type: 'bot', content_type: 'template', content_text: 'sintetico', message_id: 'wamid.e2e', status: 'sent' }).select('id').single()
      if (row.error) throw row.error
      return { messageId: row.data.id, whatsappMessageId: 'wamid.e2e' }
    })
  })

  const overview = async () => {
    const result = await readPickupNotices(ctx, admin, 'all')
    if (!result.ok) throw new Error(`${result.status} ${result.error}`)
    return result.body
  }

  it('prepares, sends once and keeps the history', async () => {
    expect(await preparePickupNotices(ctx, admin)).toMatchObject({ ok: true, body: { created: 1, ready: 1 } })
    expect(await preparePickupNotices(ctx, admin)).toMatchObject({ ok: true, body: { created: 0 } })
    expect((await overview()).policies[0]).toMatchObject({ template_status: 'APPROVED', template_problem: null })

    expect(await dispatchPickupNotices(admin, accountId, { env: {}, sendMessage })).toMatchObject({ claimed: 0 })
    expect(await dispatchPickupNotices(admin, accountId, { env: ON, sendMessage })).toMatchObject({ claimed: 1, sent: 1, errors: 0 })
    expect(await dispatchPickupNotices(admin, accountId, { env: ON, sendMessage })).toMatchObject({ claimed: 0 })
    expect(sendMessage).toHaveBeenCalledTimes(1)
    expect(sendMessage.mock.calls[0][2]).toMatchObject({ conversationId, templateName: 'qa_e2e_recojo', templateParams: ['Cliente E2E', 'Producto sintetico', 'Agencia sintetica'] })

    const [notice] = (await overview()).notices
    expect(notice).toMatchObject({ status: 'sent', attempt: 1, customer_name: 'Cliente E2E', delivery: 'accepted_not_delivered', variables: ['Cliente E2E', 'Producto sintetico', 'Agencia sintetica'] })
    const history = await readNoticeHistory(ctx, admin, notice.id)
    expect(history.ok && history.body.events.map((e) => e.event)).toEqual(['prepared', 'claimed', 'sending', 'sent'])
  })

  it.each([
    ['delivered', 'delivered'],
    ['read', 'read'],
    ['failed', 'delivery_failed_after_acceptance'],
  ])('a Meta status of %s on the chat message shows as %s, without resending', async (status, delivery) => {
    const updated = await admin.from('messages').update({ status }).eq('message_id', 'wamid.e2e')
    expect(updated.error).toBeNull()
    expect((await overview()).notices[0]).toMatchObject({ status: 'sent', delivery })
    expect(await dispatchPickupNotices(admin, accountId, { env: ON, sendMessage })).toMatchObject({ claimed: 0 })
  })

  it('never touched the existing customer message ledger', () => {
    expect(sql(`select count(*) from public.order_shipment_messages where account_id = '${accountId}'`)).toBe('0')
  })
})
