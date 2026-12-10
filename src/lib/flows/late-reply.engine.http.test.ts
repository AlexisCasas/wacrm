/* eslint-disable @typescript-eslint/no-explicit-any */
import { randomUUID } from 'node:crypto'
import { execFile } from 'node:child_process'
import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from 'vitest'
import { createClient } from '@supabase/supabase-js'

/**
 * FLOW-01 late replies: the REAL engine and the REAL 24 h sweep against a disposable Supabase (every migration), loopback only.
 * Sends are SIMULATED (same block / order-stop guard as the real sender, same `messages` row); nothing reaches Meta or a customer.
 * Time is simulated by moving the whole history of a conversation and of its flow into the past. All data is synthetic.
 * Skipped unless QA_SUPABASE_URL is set (.github/workflows/flow01-late-reply-qa.yml).
 */
const URL_ = process.env.QA_SUPABASE_URL ?? ''
const KEY = process.env.QA_SERVICE_ROLE_KEY ?? ''
const DB_URL = process.env.QA_DB_URL ?? ''
vi.setConfig({ testTimeout: 120_000, hookTimeout: 120_000 })

const sim = vi.hoisted(() => ({
  log: [] as Array<{ conversationId: string; body: string }>,
  failBody: null as null | string,
  psql: null as null | ((sql: string) => Promise<string>),
}))

vi.mock('./meta-send', () => {
  const send = async (a: any, body: string, type: string) => {
    const { assertContactCanReceive } = await import('@/lib/contacts/blocking')
    const { supabaseAdmin } = await import('./admin-client')
    await assertContactCanReceive(supabaseAdmin(), a.accountId, a.contactId, { flowRunId: a.flowRunId })
    if (sim.failBody === body) throw new Error('(#131056) pair rate limit hit (simulated)')
    const wamid = `wamid.sim.${randomUUID()}`
    sim.log.push({ conversationId: a.conversationId, body })
    await sim.psql!(`insert into public.messages (conversation_id, sender_type, content_type, content_text, message_id, status) values ('${a.conversationId}','bot','${type}','${body.replace(/'/g, "''")}','${wamid}','sent')`)
    return { whatsapp_message_id: wamid }
  }
  return {
    engineSendText: (a: any) => send(a, a.text, 'text'),
    engineSendMedia: (a: any) => send(a, a.link ?? a.mediaUrl ?? a.url, 'image'),
    engineSendInteractiveButtons: (a: any) => send(a, a.bodyText, 'interactive'),
    engineSendInteractiveList: (a: any) => send(a, a.bodyText, 'interactive'),
  }
})
vi.mock('./admin-client', () => {
  const url = process.env.QA_SUPABASE_URL ?? ''
  const client = createClient(url || 'http://invalid.local', process.env.QA_SERVICE_ROLE_KEY || 'none', {
    auth: { persistSession: false, autoRefreshToken: false },
    global: {
      fetch: (input, init) => {
        const u = typeof input === 'string' ? input : input instanceof URL ? input.href : (input as Request).url
        if (!u.startsWith(url)) throw new Error(`blocked non-local request: ${u}`)
        return fetch(input, init)
      },
    },
  })
  return { supabaseAdmin: () => client }
})

const psql = (sql: string) => new Promise<string>((resolve, reject) =>
  execFile('psql', [DB_URL, '-X', '-A', '-t', '-q', '-v', 'ON_ERROR_STOP=1', '-c', sql], { maxBuffer: 8 << 20 }, (e, out, err) => (e ? reject(new Error(err || String(e))) : resolve(out.trim()))))
sim.psql = psql
const rows = async <T = any>(q: string) => JSON.parse(await psql(`select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from (${q}) t`)) as T[]
const j = (v: unknown) => JSON.stringify(v).replace(/'/g, "''")

type Tenant = { user: string; acct: string }
type Contact = { contactId: string; conversationId: string }
type World = Tenant & { root: string; menu: string; keyword: string }
let A: Tenant
let B: Tenant
let engine: typeof import('./engine')
let sweep: (req: Request) => Promise<Response>
let seq = 0

async function tenant(): Promise<Tenant> {
  const user = randomUUID()
  await psql(`insert into auth.users (id, instance_id, aud, role, email, raw_user_meta_data, created_at, updated_at) values ('${user}','00000000-0000-0000-0000-000000000000','authenticated','authenticated','qa-${user}@example.test','{"full_name":"QA"}', now(), now())`)
  return { user, acct: await psql(`select account_id from public.profiles where user_id='${user}'`) }
}
const newFlow = async (t: Tenant, name: string, keyword?: string) =>
  psql(`insert into public.flows (user_id, account_id, name, trigger_type, trigger_config, entry_node_id) values ('${t.user}','${t.acct}','${name}','${keyword ? 'keyword' : 'manual'}','${keyword ? j({ keywords: [keyword] }) : '{}'}','start') returning id`)
const node = (flow: string, key: string, type: string, config: object) =>
  psql(`insert into public.flow_nodes (flow_id, node_key, node_type, config) values ('${flow}','${key}','${type}','${j(config)}')`)
const activate = (...flows: string[]) =>
  psql(`select set_config('app.allow_durable_wait_activation','on',true), set_config('app.flow_publication','on',true); update public.flows set status='active' where id in (${flows.map((f) => `'${f}'`).join(',')})`)

const MENU = '¿Deseas ver nuestro catálogo de promociones?'
const CATALOG = ['Aquí le enviamos las ofertas del día', 'https://media.invalid/oferta-1.jpg', 'https://media.invalid/oferta-2.jpg']
const NO_THANKS = 'Gracias, aquí estamos'

/** The FLOW-01 shape: a keyword flow that calls "Ofertas" (a menu with two buttons and a catalog) as a subflow. */
async function world(t: Tenant, opts: { subflow?: boolean; list?: boolean } = {}): Promise<World> {
  const keyword = `promo${++seq}x${randomUUID().slice(0, 6)}`
  const subflow = opts.subflow !== false
  const menu = await newFlow(t, `Ofertas ${keyword}`, subflow ? undefined : keyword)
  await node(menu, 'start', 'start', { next_node_key: 'send_buttons' })
  if (opts.list) {
    await node(menu, 'send_buttons', 'send_list', { text: MENU, button_label: 'Ver', sections: [{ title: 'Opciones', rows: [{ reply_id: 'yes', title: 'Sí', next_node_key: 'intro' }, { reply_id: 'btn_2', title: 'No', next_node_key: 'no' }] }] })
  } else {
    await node(menu, 'send_buttons', 'send_buttons', { text: MENU, buttons: [{ reply_id: 'yes', title: 'Si, ver catalago', next_node_key: 'intro' }, { reply_id: 'btn_2', title: 'No, gracias.', next_node_key: 'no' }] })
  }
  await node(menu, 'intro', 'send_message', { text: CATALOG[0], next_node_key: 'img1' })
  await node(menu, 'img1', 'send_media', { media_type: 'image', media_url: CATALOG[1], next_node_key: 'img2' })
  await node(menu, 'img2', 'send_media', { media_type: 'image', media_url: CATALOG[2], next_node_key: 'end' })
  await node(menu, 'no', 'send_message', { text: NO_THANKS, next_node_key: 'end' })
  await node(menu, 'end', 'end', {})
  let root = menu
  if (subflow) {
    root = await newFlow(t, `Talladora ${keyword}`, keyword)
    await node(root, 'start', 'start', { next_node_key: 'call' })
    await node(root, 'call', 'execute_flow', { target_flow_id: menu, next_node_key: 'end' })
    await node(root, 'end', 'end', {})
    await activate(menu, root)
  } else await activate(menu)
  return { ...t, root, menu, keyword }
}

async function contact(t: Tenant): Promise<Contact> {
  const contactId = randomUUID(); const conversationId = randomUUID(); seq += 1
  await psql(`insert into public.contacts (id,user_id,account_id,phone,name) values ('${contactId}','${t.user}','${t.acct}','+1555${String(Date.now()).slice(-5)}${String(seq).padStart(3, '0')}','Cliente sintético'); insert into public.conversations (id,user_id,account_id,contact_id) values ('${conversationId}','${t.user}','${t.acct}','${contactId}')`)
  return { contactId, conversationId }
}

const say = (w: World, c: Contact, text: string) =>
  engine.dispatchInboundToFlows({ accountId: w.acct, userId: w.user, contactId: c.contactId, conversationId: c.conversationId, isFirstInboundMessage: false, message: { kind: 'text', text, meta_message_id: `wamid.in.${randomUUID()}` } })

/** Stores the tap the way the webhook does and then dispatches it. */
async function tap(w: Tenant, c: Contact, context: string, replyId = 'yes', opts: { wamid?: string; ageHours?: number; restrict?: string[] } = {}) {
  const wamid = opts.wamid ?? `wamid.in.${randomUUID()}`
  await psql(`insert into public.messages (conversation_id, sender_type, content_type, content_text, message_id, status, interactive_reply_id, created_at) values ('${c.conversationId}','customer','interactive','x','${wamid}','delivered','${replyId}', now() - interval '${opts.ageHours ?? 0} hours') on conflict do nothing`)
  return engine.dispatchInboundToFlows({ accountId: w.acct, userId: w.user, contactId: c.contactId, conversationId: c.conversationId, isFirstInboundMessage: false, restrictToFlowIds: opts.restrict, message: { kind: 'interactive_reply', reply_id: replyId, reply_title: replyId, meta_message_id: wamid, context_message_id: context } })
}

const runs = (c: Contact) => rows(`select * from public.flow_runs where contact_id='${c.contactId}' order by started_at`)
const events = (runId: string) => rows(`select event_type, node_key, payload from public.flow_run_events where flow_run_id='${runId}' order by created_at, id`)
const codes = async (runId: string) => (await events(runId)).filter((e) => e.payload?.reason === 'late_reply_rejected').map((e) => e.payload.code)
const bodies = (c: Contact) => sim.log.filter((m) => m.conversationId === c.conversationId).map((m) => m.body)
const menuWamid = async (c: Contact) => psql(`select message_id from public.messages where conversation_id='${c.conversationId}' and sender_type='bot' and content_text='${MENU}' order by created_at desc limit 1`)

/** Moves everything that has happened so far `days` into the past, then runs the real sweep. */
async function ageAndSweep(w: World, c: Contact, days: number) {
  const back = `interval '${days} days'`
  await psql(`update public.flow_nodes set created_at = created_at - ${back} where flow_id in ('${w.root}','${w.menu}') and node_type <> 'execute_flow';
    update public.messages set created_at = created_at - ${back} where conversation_id='${c.conversationId}';
    update public.flow_run_events set created_at = created_at - ${back} where flow_run_id in (select id from public.flow_runs where contact_id='${c.contactId}');
    update public.flow_runs set started_at = started_at - ${back}, last_advanced_at = last_advanced_at - ${back} where contact_id='${c.contactId}'`)
  const res = await sweep(new Request('http://qa.invalid/api/flows/cron', { headers: { 'x-cron-secret': 'qa-cron' } }))
  expect(res.status).toBe(200)
}

/** A customer who got the menu and let it expire. */
async function expired(w: World, days = 3) {
  const c = await contact(w)
  await say(w, c, w.keyword)
  const wamid = await menuWamid(c)
  await ageAndSweep(w, c, days)
  expect((await runs(c))[0]).toMatchObject({ status: 'timed_out', end_reason: 'stale_sweep', current_node_key: 'send_buttons' })
  return { c, wamid }
}

describe.skipIf(!URL_ || !KEY || !DB_URL)('FLOW-01 late replies (disposable database, simulated sends)', () => {
  beforeAll(async () => {
    A = await tenant(); B = await tenant()
    for (const t of [A, B]) {
      await psql(`insert into public.flow_execution_enablement (account_id, subflow_execution, durable_wait_execution) values ('${t.acct}', true, true) on conflict (account_id) do update set subflow_execution=true`)
    }
    process.env.AUTOMATION_CRON_SECRET = 'qa-cron'
    process.env.FLOW_EXECUTION_SCOPE = 'all'
    engine = await import('./engine')
    sweep = (await import('@/app/api/flows/cron/route')).GET
  })
  beforeEach(() => {
    sim.failBody = null
    process.env.FLOW_LATE_REPLY_SCOPE = 'allowlist'
    process.env.FLOW_LATE_REPLY_ACCOUNT_IDS = A.acct
  })
  afterAll(() => { for (const k of ['AUTOMATION_CRON_SECRET', 'FLOW_EXECUTION_SCOPE', 'FLOW_LATE_REPLY_SCOPE', 'FLOW_LATE_REPLY_ACCOUNT_IDS']) delete process.env[k] })

  describe('the incident', () => {
    it('switched off (default): the tap is ignored exactly as in production', async () => {
      delete process.env.FLOW_LATE_REPLY_ACCOUNT_IDS
      const w = await world(A); const { c, wamid } = await expired(w, 14)
      expect(await tap(w, c, wamid)).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU])
      expect(await runs(c)).toHaveLength(1)
      const sent = (await events((await runs(c))[0].id)).find((e) => e.event_type === 'message_sent')
      expect(sent?.payload.graph_hash).toBeUndefined()
    })

    it.each([1, 3, 7, 15, 30])('a tap %i day(s) later sends the catalog once, without repeating the menu', async (days) => {
      const w = await world(A); const { c, wamid } = await expired(w, days + 0.1)
      expect(await tap(w, c, wamid)).toMatchObject({ consumed: true })
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
      const [old, fresh] = await runs(c)
      expect(old).toMatchObject({ status: 'timed_out', end_reason: 'stale_sweep_recovered' })
      expect(fresh).toMatchObject({ status: 'completed', end_reason: 'end_node', flow_id: w.menu })
      expect((await events(old.id)).find((e) => e.payload?.reason === 'late_reply_recovered')?.payload).toMatchObject({ new_flow_run_id: fresh.id, reply_id: 'yes' })
      expect((await events(fresh.id)).find((e) => e.event_type === 'started')?.payload).toMatchObject({ trigger_source: 'late_reply', recovered_from_run_id: old.id, caller_not_resumed: w.root })
    })

    it('the other button follows its own branch; a plain flow and a list work too', async () => {
      const w = await world(A); const first = await expired(w)
      await tap(w, first.c, first.wamid, 'btn_2')
      expect(bodies(first.c)).toEqual([MENU, NO_THANKS])
      for (const opts of [{ subflow: false }, { list: true }]) {
        const other = await world(A, opts); const { c, wamid } = await expired(other)
        await tap(other, c, wamid)
        expect(bodies(c)).toEqual([MENU, ...CATALOG])
      }
    })

    it('a flow saved WITHOUT changes still recovers when the send stored its version', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await psql(`update public.flow_nodes set created_at = now() where flow_id='${w.menu}'`)
      await tap(w, c, wamid)
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
    })

    it('a menu sent BEFORE the feature was switched on is recovered while its nodes are untouched', async () => {
      delete process.env.FLOW_LATE_REPLY_ACCOUNT_IDS
      const w = await world(A); const { c, wamid } = await expired(w, 14)
      process.env.FLOW_LATE_REPLY_ACCOUNT_IDS = A.acct
      await tap(w, c, wamid)
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
    })
  })

  describe('never twice', () => {
    it('the same webhook again, and a second tap, add nothing', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await tap(w, c, wamid, 'yes', { wamid: `wamid.in.same-${c.contactId}` })
      expect(await tap(w, c, wamid, 'yes', { wamid: `wamid.in.same-${c.contactId}` })).toMatchObject({ consumed: true, outcome: 'duplicate_inbound_ignored' })
      expect(await tap(w, c, wamid, 'yes')).toEqual({ consumed: false, outcome: 'no_match' })
      expect(await tap(w, c, wamid, 'btn_2')).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
    })

    it('simultaneous taps recover once', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await Promise.all([1, 2, 3, 4].map(() => tap(w, c, wamid)))
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
      expect(await runs(c)).toHaveLength(2)
    })

    it('a Meta error stops the branch, is on record, and another tap does not resend', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      sim.failBody = CATALOG[2]
      expect(await tap(w, c, wamid)).toMatchObject({ consumed: true })
      sim.failBody = null
      await tap(w, c, wamid)
      expect(bodies(c)).toEqual([MENU, CATALOG[0], CATALOG[1]])
      const fresh = (await runs(c))[1]
      expect(fresh.status).toBe('failed')
      expect((await events(fresh.id)).some((e) => e.event_type === 'error')).toBe(true)
    })

    it('an old menu is ignored once a newer run already answered the same question', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await say(w, c, w.keyword)
      await tap(w, c, await menuWamid(c))
      const before = bodies(c).length
      expect(await tap(w, c, wamid)).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toHaveLength(before)
      expect(await codes((await runs(c))[0].id)).toEqual(['superseded_by_newer_run'])
    })
  })

  describe('a newer run that the system replaced is not a person', () => {
    // A newer, already closed run of the same contact, as the keyword / manual replacement and the agent takeover leave it.
    const newerRun = (c: Contact, status: string, reason: string) => psql(`insert into public.flow_runs (flow_id, account_id, user_id, contact_id, conversation_id, status, end_reason, current_node_key, vars, started_at, ended_at)
      select flow_id, account_id, user_id, contact_id, conversation_id, '${status}', '${reason}', current_node_key, '{}'::jsonb, now(), now() from public.flow_runs where contact_id='${c.contactId}' order by started_at limit 1`)

    it.each(['replaced_by_keyword_flow', 'replaced_by_manual_flow'])('%s: the tap is still answered', async (reason) => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await newerRun(c, 'paused_by_agent', reason)
      expect(await tap(w, c, wamid)).toMatchObject({ consumed: true })
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
    })
    it.each([['paused_by_agent', 'agent_replied'], ['paused_by_agent', 'order_confirmed'], ['handed_off', 'fallback_exhausted']])('%s / %s: still refused', async (status, reason) => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await newerRun(c, status, reason)
      expect(await tap(w, c, wamid)).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU])
      expect(await codes((await runs(c)).find((r) => r.end_reason === 'stale_sweep')!.id)).toEqual(['agent_intervened'])
    })
  })

  describe('reasons not to answer', () => {
    const refuses = async (code: string, arrange: (w: World, c: Contact) => Promise<unknown>, opts: Parameters<typeof tap>[4] = {}, replyId = 'yes') => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await arrange(w, c)
      const result = await tap(w, c, wamid, replyId, opts)
      expect(result).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU])
      const old = (await runs(c))[0]
      expect(await codes(old.id)).toEqual([code])
      expect(old.end_reason).not.toBe('stale_sweep_recovered')
    }

    it('order confirmed, also after automations are resumed', async () => {
      const stop = (c: Contact, resumed: boolean) => psql(`insert into public.contact_automation_settings (contact_id, account_id, keyword_automations_paused, order_stop_at, updated_at) select '${c.contactId}', account_id, ${!resumed}, now(), now() + interval '${resumed ? 1 : 0} second' from public.contacts where id='${c.contactId}'`)
      await refuses('order_confirmed', (_w, c) => stop(c, false))
      await refuses('order_confirmed', (_w, c) => stop(c, true))
    })
    it('automations paused by an operator', () => refuses('automations_paused', (_w, c) => psql(`insert into public.contact_automation_settings (contact_id, account_id, keyword_automations_paused) select '${c.contactId}', account_id, true from public.contacts where id='${c.contactId}'`)))
    it('blocked contact', () => refuses('contact_blocked', (_w, c) => psql(`update public.contacts set blocked = true, blocked_at = now() where id='${c.contactId}'`)))
    it('a person wrote after the menu', () => refuses('agent_intervened', (_w, c) => psql(`insert into public.messages (conversation_id, sender_type, content_type, content_text, message_id, status) values ('${c.conversationId}','agent','text','hola','wamid.agent.${randomUUID()}','sent')`)))
    it.each([['paused_by_agent', 'agent_replied'], ['handed_off', 'fallback_exhausted'], ['failed', 'send_media_failed'], ['completed', 'end_node']])('a run that ended as %s', (status, reason) =>
      refuses('run_not_expired', (_w, c) => psql(`update public.flow_runs set status='${status}', end_reason='${reason}' where contact_id='${c.contactId}'`)))
    it('the flow was edited and re-saved', () => refuses('flow_version_changed', (w) => psql(`update public.flow_nodes set config = jsonb_set(config,'{text}','"Precio nuevo"') where flow_id='${w.menu}' and node_key='intro'`)))
    it('an old menu (no stored version) whose flow was saved afterwards', () => refuses('flow_version_changed', async (w, c) => {
      await psql(`update public.flow_run_events set payload = payload - 'graph_hash' where flow_run_id in (select id from public.flow_runs where contact_id='${c.contactId}')`)
      await psql(`update public.flow_nodes set created_at = now() where flow_id='${w.menu}'`)
    }))
    it('the flow was archived, or its caller was', async () => {
      await refuses('flow_not_active', (w) => psql(`update public.flows set status='archived' where id='${w.menu}'`))
      await refuses('flow_not_active', (w) => psql(`update public.flows set status='draft' where id='${w.root}'`))
    })
    it('the tap is processed after the 24 h service window closed', () => refuses('service_window_closed', async () => {}, { ageHours: 30 }))
    it('an option id the menu does not have', () => refuses('option_not_found', async () => {}, {}, 'no_such_option'))

    it('a deleted flow: nothing is sent and nothing breaks', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await psql(`delete from public.flows where id='${w.menu}'`)
      expect(await tap(w, c, wamid)).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU])
    })

    it('a phone-less (restricted) contact is left as before', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      expect(await tap(w, c, wamid, 'yes', { restrict: [w.root, w.menu] })).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU])
    })
  })

  describe('accounts stay apart', () => {
    it('an account that is not listed gets no recovery', async () => {
      const w = await world(B); const { c, wamid } = await expired(w)
      expect(await tap(w, c, wamid)).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(c)).toEqual([MENU])
    })

    it("a message id of another account's conversation does nothing", async () => {
      process.env.FLOW_LATE_REPLY_SCOPE = 'all'
      const wa = await world(A); const wb = await world(B)
      const mine = await expired(wa); const theirs = await expired(wb)
      expect(await tap(wa, mine.c, theirs.wamid)).toEqual({ consumed: false, outcome: 'no_match' })
      expect(bodies(mine.c)).toEqual([MENU])
      expect(bodies(theirs.c)).toEqual([MENU])
      expect((await runs(theirs.c))[0].end_reason).toBe('stale_sweep')
    })
  })

  describe('normal taps are unchanged', () => {
    it.each([true, false])('within 24 h the waiting run advances (feature on: %s)', async (on) => {
      if (!on) delete process.env.FLOW_LATE_REPLY_ACCOUNT_IDS
      const w = await world(A); const c = await contact(w)
      await say(w, c, w.keyword)
      expect(await tap(w, c, await menuWamid(c))).toMatchObject({ consumed: true })
      expect(bodies(c)).toEqual([MENU, ...CATALOG])
      const all = await runs(c)
      expect(all).toHaveLength(1)
      expect(all[0]).toMatchObject({ status: 'completed', end_reason: 'end_node' })
    })

    it('with a run waiting, an older menu is answered by that run, not by recovery', async () => {
      const w = await world(A); const { c, wamid } = await expired(w)
      await say(w, c, w.keyword)
      await tap(w, c, wamid)
      expect(bodies(c)).toEqual([MENU, MENU, ...CATALOG])
      expect((await runs(c))[0].end_reason).toBe('stale_sweep')
    })
  })
})
