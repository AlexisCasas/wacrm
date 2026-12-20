import { createHmac, randomUUID } from 'node:crypto'
import { execFile, spawn } from 'node:child_process'
import { beforeAll, describe, expect, it, vi } from 'vitest'
import { createClient } from '@supabase/supabase-js'

/**
 * FLOW-TURN-01: SEPARATE operating-system processes (one vitest run each) walking the same contact against one disposable PostgreSQL 17
 * behind PostgREST. Meta is simulated: each "send" is a row in qa_sends. What is not proven here: Meta's real latency, acceptance and
 * delivery, and the deployed Next.js server. Skipped unless QA_REST_URL is set (qa/flow-turns/run.sh).
 *
 * This file is both the driver and the worker: with QA_WORKER set it performs one action and exits.
 */
const REST = process.env.QA_REST_URL ?? ''
const CONTAINER = process.env.QA_PG_CONTAINER ?? ''
const WORKER = process.env.QA_WORKER ? JSON.parse(process.env.QA_WORKER) as Job : null
vi.setConfig({ testTimeout: 180_000, hookTimeout: 60_000 })

interface Job {
  action: 'dispatch' | 'recover' | 'resume' | 'drain'
  account: string; user: string; contact: string; conversation: string; text?: string; reply?: string
  /** Block inside this send (1-based, counted per contact) until the gate row exists. */
  holdAt?: number
  /** Kill this process inside this send, after "Meta" accepted it. */
  dieAt?: number
  /** Kill this process this many milliseconds after starting. */
  dieAfterMs?: number
  /** These database functions answer with an error after their first `after` calls. */
  failRpc?: { fn: string; after: number }
  /** Every read of this table fails, as during a database outage. */
  failRead?: string
  /** Kill this process just before or just after its `nth` update of the queue: every transition of a queued message. */
  dieOnQueueWrite?: { nth: number; when: 'before' | 'after' }
  wamid?: string
  redelivery?: boolean
}

const psql = (sql: string) => new Promise<string>((resolve, reject) => execFile('docker', ['exec', '-i', CONTAINER, 'psql', '-U', 'supabase_admin', '-h', '/var/run/postgresql', '-d', 'postgres', '-X', '-A', '-t', '-q', '-v', 'ON_ERROR_STOP=1', '-c', sql], { maxBuffer: 8 << 20 }, (e, out, err) => (e ? reject(new Error(err || String(e))) : resolve(out.trim()))))
const rows = async <T = Record<string, any>>(q: string) => JSON.parse(await psql(`select coalesce(jsonb_agg(to_jsonb(t)), '[]'::jsonb) from (${q}) t`)) as T[] // eslint-disable-line @typescript-eslint/no-explicit-any

const q = (v: string) => `'${v.replace(/'/g, "''")}'`
async function record(body: string) {
  const job = WORKER!
  await psql(`insert into public.qa_sends (contact_id, body, pid) values (${q(job.contact)}, ${q(body)}, ${process.pid})`)
  const n = Number(await psql(`select count(*) from public.qa_sends where contact_id=${q(job.contact)}`))
  if (job.holdAt === n) while (!Number(await psql(`select count(*) from public.qa_gate where contact_id=${q(job.contact)}`))) await new Promise((r) => setTimeout(r, 200))
  if (job.dieAt === n) process.kill(process.pid, 'SIGKILL')
  return { whatsapp_message_id: `wamid.sim.${job.contact}.${n}` }
}
vi.mock('./meta-send', () => ({
  engineSendText: async (a: { text: string }) => record(a.text),
  engineSendMedia: async (a: { link: string }) => record(a.link),
  engineSendInteractiveButtons: async () => record('buttons'),
  engineSendInteractiveList: async () => record('list'),
}))
vi.mock('@/lib/automations/engine', () => ({ runAutomationsForTrigger: async (a: { triggerType: string }) => { await record(`AUTO:${a.triggerType}`) } }))
vi.mock('@/lib/ai/auto-reply', () => ({ dispatchInboundToAiReply: async () => { await record('AI') } }))
vi.mock('./admin-client', () => {
  const b64 = (v: unknown) => Buffer.from(JSON.stringify(v)).toString('base64url')
  const head = b64({ alg: 'HS256', typ: 'JWT' }); const body = b64({ role: 'service_role', iat: Math.floor(Date.now() / 1000), exp: Math.floor(Date.now() / 1000) + 3600 })
  const token = `${head}.${body}.${createHmac('sha256', process.env.QA_JWT_SECRET ?? '').update(`${head}.${body}`).digest('base64url')}`
  const url = process.env.QA_REST_URL ?? ''
  // This integration suite is skipped in ordinary CI. Do not construct the
  // Supabase Realtime client unless the disposable QA stack is configured:
  // Node 20 has no native WebSocket, and creating the unused client fails
  // at import time before describe.skipIf() can skip the suite.
  const client = url && process.env.QA_PG_CONTAINER ? createClient(url, token, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { fetch: async (input, init) => {
      const u = typeof input === 'string' ? input : input instanceof URL ? input.href : (input as Request).url
      if (!u.startsWith(url)) throw new Error(`blocked: ${u}`)
      const job = JSON.parse(process.env.QA_WORKER ?? '{}') as Job
      if (job.failRpc && u.includes(`/rpc/${job.failRpc.fn}`) && (rpcSeen += 1) > job.failRpc.after) return new Response(JSON.stringify({ code: 'XX000', message: 'qa failure' }), { status: 500, headers: { 'content-type': 'application/json' } })
      if (job.failRead && (init?.method ?? 'GET') === 'GET' && u.includes(`/${job.failRead}?`)) return new Response(JSON.stringify({ code: 'XX000', message: 'qa failure' }), { status: 500, headers: { 'content-type': 'application/json' } })
      const dies = job.dieOnQueueWrite && init?.method === 'PATCH' && u.includes('/flow_inbound_queue') && (queueWrites += 1) === job.dieOnQueueWrite.nth
      if (dies && job.dieOnQueueWrite!.when === 'before') process.kill(process.pid, 'SIGKILL')
      const response = await fetch(u.replace('/rest/v1', ''), init)
      if (dies) process.kill(process.pid, 'SIGKILL')
      return response
    } },
  }) : null
  let rpcSeen = 0
  let queueWrites = 0
  return { supabaseAdmin: () => {
    if (!client) throw new Error('Disposable QA PostgREST/PostgreSQL not configured')
    return client
  } }
})

async function work(job: Job) {
  const engine = await import('./engine')
  if (job.dieAfterMs) setTimeout(() => process.kill(process.pid, 'SIGKILL'), job.dieAfterMs)
  if (job.action === 'recover') return engine.recoverStrandedRuns({ accountIds: [job.account], mode: 'active' })
  if (job.action === 'resume') return engine.resumeDueFlowWaits({ accountIds: [job.account] })
  if (job.action === 'drain') return engine.drainDueFlowInbound()
  const wamid = job.wamid ?? `wamid.in.${randomUUID()}`
  return engine.dispatchInboundToFlows({
    accountId: job.account, userId: job.user, contactId: job.contact, conversationId: job.conversation, isFirstInboundMessage: false,
    redelivery: job.redelivery,
    message: job.reply ? { kind: 'interactive_reply', reply_id: job.reply, reply_title: job.reply, meta_message_id: wamid } : { kind: 'text', text: job.text!, meta_message_id: wamid },
  })
}

describe.skipIf(!WORKER)('flow turn worker', () => {
  it('runs one action', async () => { console.log(`WORKER-RESULT ${JSON.stringify(await work(WORKER!))}`) })
})

// ---------------------------------------------------------------------------------------------------------------- driver
/** Starts another process. Resolves with what it returned, or null when it died. */
function start(job: Job, env: Record<string, string> = {}) {
  const child = spawn('npx', ['vitest', 'run', 'src/lib/flows/contact-turn.engine.http.test.ts', '--disableConsoleIntercept'], { env: { ...process.env, ...env, QA_WORKER: JSON.stringify(job) } })
  let out = ''
  child.stdout.on('data', (d) => { out += d })
  child.stderr.on('data', (d) => { out += d })
  return new Promise<Record<string, unknown> | null>((resolve, reject) => child.on('close', (code) => {
    const line = out.split('\n').find((l) => l.includes('WORKER-RESULT '))
    if (line) resolve(JSON.parse(line.slice(line.indexOf('WORKER-RESULT ') + 14)))
    else if (job.dieAt || job.dieAfterMs || job.dieOnQueueWrite) resolve(null)
    else reject(new Error(`worker ${job.action} failed (${code}): ${out.slice(-2000)}`))
  }))
}

const UA = 'a1000000-0000-4000-8000-000000000001'
let account = ''
let seq = 0
type N = { k: string; t: string; c: Record<string, unknown> }
async function scenario(nodes: N[]) {
  const n = ++seq // read once: concurrent scenarios must not share a phone
  const keyword = `turn${n}x${Math.floor(Math.random() * 1e6)}`
  const flow = (await psql(`insert into public.flows (user_id, account_id, name, trigger_type, trigger_config, entry_node_id) values ('${UA}','${account}',${q(keyword)},'keyword','{"keywords":["${keyword}"]}','start') returning id`)).split('\n')[0]
  for (const node of nodes) await psql(`insert into public.flow_nodes (flow_id, node_key, node_type, config) values ('${flow}','${node.k}','${node.t}',${q(JSON.stringify(node.c))})`)
  await psql(`select set_config('app.flow_publication','on',true); update public.flows set status='active' where id='${flow}'`)
  const contact = randomUUID(); const conversation = randomUUID()
  await psql(`insert into public.contacts (id,user_id,account_id,phone,name) values ('${contact}','${UA}','${account}','+1561${String(n).padStart(7, '0')}','sim'); insert into public.conversations (id,user_id,account_id,contact_id) values ('${conversation}','${UA}','${account}','${contact}')`)
  return { keyword, job: { account, user: UA, contact, conversation } }
}
const message = (k: string, body: string, next: string): N => ({ k, t: 'send_message', c: { text: body, next_node_key: next } })
const start_ = (next: string): N => ({ k: 'start', t: 'start', c: { next_node_key: next } })
const end: N = { k: 'end', t: 'end', c: {} }
const asking = [start_('ask'), { k: 'ask', t: 'send_buttons', c: { text: '?', buttons: [{ reply_id: 'yes', title: 'Yes', next_node_key: 'a' }] } }, message('a', 'A', 'b'), message('b', 'B', 'end'), end]
const straight = [start_('a'), message('a', 'A', 'b'), message('b', 'B', 'end'), end]
const delayed = [start_('pause'), { k: 'pause', t: 'delay', c: { seconds: 20, next_node_key: 'a' } }, message('a', 'A', 'end'), end]

const sends = async (contact: string) => (await rows<{ body: string }>(`select body from public.qa_sends where contact_id='${contact}' order by id`)).map((r) => r.body)
const open = (contact: string) => psql(`insert into public.qa_gate values ('${contact}')`)
const run = async (contact: string) => (await rows(`select id, status, end_reason from public.flow_runs where contact_id='${contact}' order by started_at desc limit 1`))[0]
const age = (contact: string) => psql(`update public.flow_runs set last_advanced_at = clock_timestamp() - interval '10 minutes' where contact_id='${contact}' and status='active'`)
const expire = (contact: string) => psql(`update public.flow_contact_turns set lease_until = clock_timestamp() - interval '1 second' where contact_id='${contact}'`)
async function until(condition: () => Promise<boolean>) {
  for (let i = 0; i < 300; i += 1) { if (await condition()) return; await new Promise((r) => setTimeout(r, 200)) }
  throw new Error('condition never met')
}

describe.skipIf(!REST || !CONTAINER || Boolean(WORKER))('one contact, several processes', () => {
  beforeAll(async () => {
    account = await psql(`select account_id from public.profiles where user_id='${UA}'`)
    await psql(`create table if not exists public.qa_sends (id serial, contact_id uuid, body text, pid int, at timestamptz not null default clock_timestamp()); create table if not exists public.qa_gate (contact_id uuid)`)
  })

  it('a second tap in another process while the first is still sending sends nothing twice, past several lease lengths', async () => {
    const s = await scenario(asking)
    await start({ ...s.job, action: 'dispatch', text: s.keyword })
    const lease = { FLOW_TURN_LEASE_SECONDS: '3' }
    const first = start({ ...s.job, action: 'dispatch', reply: 'yes', holdAt: 2 }, lease)
    await until(async () => (await sends(s.job.contact)).length === 2)
    await new Promise((r) => setTimeout(r, 8_000)) // longer than the lease: only the heartbeat keeps it
    expect(await start({ ...s.job, action: 'dispatch', reply: 'yes' }, lease)).toMatchObject({ outcome: 'waiting' })
    await open(s.job.contact)
    await first
    expect(await sends(s.job.contact)).toEqual(['buttons', 'A', 'B'])
    expect(await run(s.job.contact)).toMatchObject({ status: 'completed' })
    expect(await psql(`select count(*) from public.flow_contact_turns where contact_id='${s.job.contact}'`)).toBe('0')
  })

  it('recovery in another process leaves a live pass alone', async () => {
    const s = await scenario(straight)
    const first = start({ ...s.job, action: 'dispatch', text: s.keyword, holdAt: 1 })
    await until(async () => (await sends(s.job.contact)).length === 1)
    await age(s.job.contact)
    expect(await start({ ...s.job, action: 'recover' })).toMatchObject({ skipped: 1, ambiguous: 0, resumed: 0 })
    await open(s.job.contact)
    await first
    expect(await sends(s.job.contact)).toEqual(['A', 'B'])
    expect(await run(s.job.contact)).toMatchObject({ status: 'completed' })
  })

  it('killed after Meta accepted and before the confirmation: nothing is repeated, the run is closed as unknown', async () => {
    const s = await scenario(straight)
    expect(await start({ ...s.job, action: 'dispatch', text: s.keyword, dieAt: 1 })).toBeNull()
    await age(s.job.contact)
    expect(await start({ ...s.job, action: 'recover' })).toMatchObject({ skipped: 1 }) // the dead process's lease has not expired yet
    await expire(s.job.contact)
    expect(await start({ ...s.job, action: 'recover' })).toMatchObject({ ambiguous: 1 })
    expect(await sends(s.job.contact)).toEqual(['A'])
    expect(await run(s.job.contact)).toMatchObject({ status: 'failed', end_reason: 'send_outcome_unknown' })
  })

  it('killed between two sends: the sent one is not repeated and the run is left closed for review', async () => {
    const s = await scenario([start_('a'), message('a', 'A', 'pause'), { k: 'pause', t: 'delay', c: { seconds: 20, next_node_key: 'b' } }, message('b', 'B', 'end'), end])
    const first = start({ ...s.job, action: 'dispatch', text: s.keyword, dieAfterMs: 9_000 })
    await until(async () => Number(await psql(`select count(*) from public.flow_run_events e join public.flow_runs r on r.id=e.flow_run_id where r.contact_id='${s.job.contact}' and e.event_type='message_sent'`)) === 1)
    await psql(`select pg_sleep(0.1)`)
    expect(await first).toBeNull()
    await age(s.job.contact); await expire(s.job.contact)
    // The events must be newer than the aged cursor, as they are for a real run.
    expect(await start({ ...s.job, action: 'recover' })).toMatchObject({ unsafe: 1, resumed: 0 })
    expect(await sends(s.job.contact)).toEqual(['A'])
    expect(await run(s.job.contact)).toMatchObject({ status: 'failed', end_reason: 'recovery_not_safe' })
  })

  it('killed before anything was sent: resumed once by another process', async () => {
    const s = await scenario(delayed)
    expect(await start({ ...s.job, action: 'dispatch', text: s.keyword, dieAfterMs: 8_000 })).toBeNull()
    await age(s.job.contact); await expire(s.job.contact)
    expect(await start({ ...s.job, action: 'recover' })).toMatchObject({ resumed: 1 })
    expect(await sends(s.job.contact)).toEqual(['A'])
    expect(await run(s.job.contact)).toMatchObject({ status: 'completed' })
  })

  it('a stalled process whose lease was taken over sends nothing more', async () => {
    const s = await scenario(straight)
    const first = start({ ...s.job, action: 'dispatch', text: s.keyword, holdAt: 1 })
    await until(async () => (await sends(s.job.contact)).length === 1)
    await psql(`update public.flow_contact_turns set holder = gen_random_uuid(), lease_until = clock_timestamp() + interval '1 minute' where contact_id='${s.job.contact}'`)
    await open(s.job.contact)
    await first
    expect(await sends(s.job.contact)).toEqual(['A'])
    expect(await run(s.job.contact)).toMatchObject({ status: 'active' })
  })

  it('only the service role can use the turn', async () => {
    const granted = await psql(`select has_table_privilege('authenticated','public.flow_contact_turns','select')::text || has_function_privilege('authenticated','public.flow_turn_acquire(uuid,uuid,uuid,integer)','execute')::text || has_function_privilege('anon','public.flow_turn_release(uuid,uuid,uuid)','execute')::text`)
    expect(granted).toBe('falsefalsefalse')
  })
})

// ---------------------------------------------------------------------------------------------------------------- lanes
describe.skipIf(!REST || !CONTAINER || Boolean(WORKER))('two lanes, one turn, several processes', () => {
  const PRODUCT = randomUUID(); const DEST = randomUUID()
  beforeAll(async () => {
    account = await psql(`select account_id from public.profiles where user_id='${UA}'`)
    await psql(`create table if not exists public.qa_sends (id serial, contact_id uuid, body text, pid int, at timestamptz not null default clock_timestamp()); create table if not exists public.qa_gate (contact_id uuid)`)
    await psql(`insert into public.custom_fields (id,user_id,account_id,field_name) values ('${PRODUCT}','${UA}','${account}','qa producto'), ('${DEST}','${UA}','${account}','qa destino')`)
    await psql(`insert into public.account_flow_followup_settings (account_id, mode, product_field_id, destination_field_id) values ('${account}','on','${PRODUCT}','${DEST}')`)
    // Only in this disposable database: the global index stays in production until a later migration, so lanes cannot run there.
    await psql(`drop index if exists public.idx_one_active_run_per_contact`)
  })

  const set = (k: string, field: string, next: string): N => ({ k, t: 'set_contact_field', c: { field: `custom:${field}`, value: 'x', next_node_key: next } })
  const product = [start_('mark'), set('mark', PRODUCT, 'p1'), message('p1', 'P1', 'p2'), message('p2', 'P2', 'end'), end]
  const destination = [start_('mark'), set('mark', DEST, 'd'), message('d', 'DEST', 'end'), end]
  async function twoFlows() {
    const p = await scenario(product)
    const d = await scenario(destination) // its own contact is unused; only the keyword matters
    return { job: p.job, product: p.keyword, destination: d.keyword }
  }
  const queued = (contact: string) => psql(`select count(*) from public.flow_inbound_queue where contact_id='${contact}' and state <> 'done'`)

  it('a destination asked for in another process while the product is sending goes out afterwards, once', async () => {
    const s = await twoFlows()
    const first = start({ ...s.job, action: 'dispatch', text: s.product, holdAt: 1 })
    await until(async () => (await sends(s.job.contact)).length === 1)
    expect(await start({ ...s.job, action: 'dispatch', text: s.destination })).toMatchObject({ outcome: 'queued', consumed: true })
    expect(await sends(s.job.contact)).toEqual(['P1'])
    expect(await queued(s.job.contact)).toBe('1')
    await open(s.job.contact)
    await first
    expect(await sends(s.job.contact)).toEqual(['P1', 'P2', 'DEST'])
    expect(await queued(s.job.contact)).toBe('0')
    expect(await psql(`select count(*) from public.flow_inbound_uses where contact_id='${s.job.contact}'`)).toBe('1')
  })

  it('the holder dies with a message waiting: the cron of another process sends it, once', async () => {
    const s = await twoFlows()
    const first = start({ ...s.job, action: 'dispatch', text: s.product, holdAt: 1, dieAt: 1 })
    await until(async () => (await sends(s.job.contact)).length === 1)
    expect(await start({ ...s.job, action: 'dispatch', text: s.destination })).toMatchObject({ outcome: 'queued' })
    await open(s.job.contact)
    expect(await first).toBeNull()
    expect(await start({ ...s.job, action: 'drain' })).toMatchObject({ handled: 0 }) // the dead holder's lease still runs
    await expire(s.job.contact)
    expect(await start({ ...s.job, action: 'drain' })).toMatchObject({ handled: 1 })
    expect(await start({ ...s.job, action: 'drain' })).toMatchObject({ contacts: 0, handled: 0 })
    expect(await sends(s.job.contact)).toEqual(['P1', 'DEST'])
  })

  it('dies while sending a queued message, after Meta accepted it: it is not sent again', async () => {
    const s = await twoFlows()
    const first = start({ ...s.job, action: 'dispatch', text: s.product, holdAt: 1, dieAt: 1 })
    await until(async () => (await sends(s.job.contact)).length === 1)
    await start({ ...s.job, action: 'dispatch', text: s.destination })
    await open(s.job.contact)
    await first
    await expire(s.job.contact)
    expect(await start({ ...s.job, action: 'drain', dieAt: 2 })).toBeNull()
    expect(await queued(s.job.contact)).toBe('1')
    await expire(s.job.contact)
    expect(await start({ ...s.job, action: 'drain' })).toMatchObject({ handled: 1 })
    expect(await sends(s.job.contact)).toEqual(['P1', 'DEST'])
    expect(await queued(s.job.contact)).toBe('0')
  })

  // ---- a message that waited and that no flow uses goes on to automations and AI, once, whatever dies
  async function seeded() {
    const s = await scenario([start_('end'), end])
    const wamid = `wamid.in.${randomUUID()}`
    const input = { accountId: account, userId: UA, contactId: s.job.contact, conversationId: s.job.conversation, isFirstInboundMessage: false, message: { kind: 'text', text: 'nothing matches this', meta_message_id: wamid } }
    const downstream = { conversationId: s.job.conversation, configOwnerUserId: UA, text: 'nothing matches this', interactiveReplyId: null, automations: true, ai: { suppressWhenAutomationsActive: true } }
    await psql(`insert into public.flow_inbound_queue (account_id, contact_id, message_wamid, input, downstream) values ('${account}','${s.job.contact}',${q(wamid)},${q(JSON.stringify(input))},${q(JSON.stringify(downstream))})`)
    return { job: s.job, wamid }
  }
  const row = async (contact: string) => (await rows<{ state: string; review_reason: string | null; input: Record<string, unknown> }>(`select state, review_reason, input from public.flow_inbound_queue where contact_id='${contact}'`))[0]
  const EVERY_STAGE = ['AUTO:new_message_received', 'AUTO:keyword_match', 'AI']

  it.each([
    [1, 'before', 'done'], [1, 'after', 'done'], [2, 'before', 'done'], [2, 'after', 'done'], [3, 'before', 'done'], [3, 'after', 'done'], [4, 'before', 'done'],
    [4, 'after', 'review'], [5, 'before', 'review'], [5, 'after', 'done'], [6, 'before', 'done'], [6, 'after', 'review'], [7, 'before', 'review'], [7, 'after', 'done'],
  ] as const)('killed at queue write %i (%s): every stage runs at most once and the message ends %s', async (nth, when, expected) => {
    const s = await seeded()
    expect(await start({ ...s.job, action: 'drain', dieOnQueueWrite: { nth, when } })).toBeNull()
    await expire(s.job.contact)
    await start({ ...s.job, action: 'drain' })
    const ran = await sends(s.job.contact)
    for (const stage of EVERY_STAGE) expect(ran.filter((r) => r === stage).length).toBeLessThanOrEqual(1)
    const after = await row(s.job.contact)
    expect(after.state).toBe(expected)
    if (expected === 'done') { expect(ran).toEqual(EVERY_STAGE); expect(after.input).toEqual({}) }
    else expect(after.review_reason).toMatch(/_outcome_unknown$/)
    expect(await start({ ...s.job, action: 'dispatch', text: 'nothing matches this', wamid: s.wamid, redelivery: true })).toMatchObject({ outcome: 'duplicate_inbound_ignored' })
    expect(await sends(s.job.contact)).toEqual(ran)
  })

  // ---- the database cannot confirm the turn
  const noTurn = { fn: 'flow_turn_acquire', after: 0 }
  it('turn not confirmed: a lane account stores the message, sends nothing, and sends it once when the database is back', async () => {
    const s = await twoFlows()
    const wamid = `wamid.in.${randomUUID()}`
    expect(await start({ ...s.job, action: 'dispatch', text: s.destination, wamid, failRpc: noTurn })).toMatchObject({ outcome: 'queued' })
    expect(await start({ ...s.job, action: 'drain', failRpc: noTurn })).toMatchObject({ handled: 0 })
    expect(await sends(s.job.contact)).toEqual([])
    expect(await start({ ...s.job, action: 'drain' })).toMatchObject({ handled: 1 })
    expect(await start({ ...s.job, action: 'dispatch', text: s.destination, wamid, redelivery: true })).toMatchObject({ outcome: 'duplicate_inbound_ignored' })
    expect(await sends(s.job.contact)).toEqual(['DEST'])
  })

  it('turn lost to a database error mid-pass: nothing more is sent, and recovery continues from the next message only', async () => {
    const s = await twoFlows()
    await start({ ...s.job, action: 'dispatch', text: s.product, failRpc: { fn: 'flow_turn_renew', after: 1 } })
    expect(await sends(s.job.contact)).toEqual(['P1'])
    await age(s.job.contact)
    await psql(`update public.flow_run_events set created_at = created_at - interval '20 minutes' where flow_run_id in (select id from public.flow_runs where contact_id='${s.job.contact}')`)
    expect(await start({ ...s.job, action: 'recover', failRpc: noTurn })).toMatchObject({ skipped: 1, resumed: 0 })
    expect(await start({ ...s.job, action: 'recover' })).toMatchObject({ resumed: 1 })
    expect(await sends(s.job.contact)).toEqual(['P1', 'P2'])
  })

  it('an account without lanes keeps sending when the turn cannot be confirmed', async () => {
    const s = await twoFlows()
    // The switch cannot go off while follow-ups are active (database guard): close what the earlier cases left.
    await psql(`update public.flow_runs set status='paused_by_agent', ended_at=now() where account_id='${account}' and status='active' and lane <> 'main'`)
    await psql(`update public.account_flow_followup_settings set mode='off' where account_id='${account}'`)
    try {
      await start({ ...s.job, action: 'dispatch', text: s.product, failRpc: noTurn })
      expect(await sends(s.job.contact)).toEqual(['P1', 'P2'])
      expect(await queued(s.job.contact)).toBe('0')
    } finally {
      await psql(`update public.account_flow_followup_settings set mode='on' where account_id='${account}'`)
    }
  })

  // ---- the lane setting cannot be read: every worker is a new process, so none has ever read it
  const unreadable = 'account_flow_followup_settings'
  it.each(['on', 'off'])('setting unreadable on a new process (%s account): stored once by several processes, sent once after recovery', async (mode) => {
    const s = await twoFlows()
    await psql(`update public.flow_runs set status='paused_by_agent', ended_at=now() where account_id='${account}' and status='active' and lane <> 'main'`)
    await psql(`update public.account_flow_followup_settings set mode='${mode}' where account_id='${account}'`)
    try {
      const wamid = `wamid.in.${randomUUID()}`
      const job = { ...s.job, action: 'dispatch' as const, text: s.destination, wamid }
      const both = await Promise.all([start({ ...job, failRead: unreadable }), start({ ...job, failRead: unreadable })])
      for (const r of both) expect(r).toMatchObject({ consumed: true })
      for (let i = 0; i < 6; i++) await start({ ...s.job, action: 'drain', failRead: unreadable })
      expect(await sends(s.job.contact)).toEqual([])
      expect(await psql(`select state || attempts::text from public.flow_inbound_queue where contact_id='${s.job.contact}'`)).toBe('pending0')
      await Promise.all([start({ ...s.job, action: 'drain' }), start({ ...s.job, action: 'drain' })])
      await start({ ...s.job, action: 'drain' })
      expect(await sends(s.job.contact)).toEqual(['DEST'])
      expect(await queued(s.job.contact)).toBe('0')
    } finally {
      await psql(`update public.account_flow_followup_settings set mode='on' where account_id='${account}'`)
    }
  })

  // ---- payment reminder (migration 20270216000000)
  async function reminderScenario() {
    const s = await twoFlows()
    const r = await scenario([start_('r1'), message('r1', 'R1', 'r2'), message('r2', 'R2', 'end'), end])
    await psql(`insert into public.flow_followup_roles (account_id, flow_id, role) select '${account}', id, 'payment_reminder' from public.flows where trigger_config->'keywords' ? ${q(r.keyword)}`)
    return { ...s, reminder: r.keyword }
  }
  const lanes = (contact: string) => psql(`select coalesce(string_agg(lane, ',' order by lane), '') from public.flow_runs where contact_id='${contact}'`)

  it('while the reminder is sending, another process queues a destination and a seller pause leaves it running', async () => {
    const s = await reminderScenario()
    const first = start({ ...s.job, action: 'dispatch', text: s.reminder, holdAt: 1 })
    await until(async () => (await sends(s.job.contact)).length === 1)
    expect(await start({ ...s.job, action: 'dispatch', text: s.destination })).toMatchObject({ outcome: 'queued' })
    expect(await psql(`select public.flow_pause_for_seller('${account}','${s.job.contact}')`)).toBe('0')
    await open(s.job.contact)
    await first
    expect(await sends(s.job.contact)).toEqual(['R1', 'R2', 'DEST'])
    expect(await lanes(s.job.contact)).toBe('main,reminder')
  })

  it('two processes starting the same reminder at once send it once', async () => {
    const s = await reminderScenario()
    const job = { ...s.job, action: 'dispatch' as const, text: s.reminder }
    await Promise.all([start(job), start(job)])
    for (let i = 0; i < 3; i++) await start({ ...s.job, action: 'drain' })
    const sent = await sends(s.job.contact)
    expect(sent.slice(0, 2)).toEqual(['R1', 'R2'])
    // the second message is a new message: once the first run has finished it may start the reminder again, never overlap it
    expect(['R1,R2', 'R1,R2,R1,R2']).toContain(sent.join(','))
  })

  // ---- how long a message really waits behind a product sequence. Measured, not promised: no latency is asserted.
  // 7 messages with 33 s of pauses between them, about the median product sequence observed in production (34 s). Meta is
  // simulated (no network latency) and there is no cron here, so the real wait can be longer.
  const sequence = [start_('mark'), set('mark', PRODUCT, 'm1'), ...[1, 2, 3, 4, 5, 6].flatMap((i) => [
    message(`m${i}`, `M${i}`, `w${i}`), { k: `w${i}`, t: 'delay', c: { seconds: i === 6 ? 3 : 5, next_node_key: i === 6 ? 'm7' : `m${i + 1}` } } as N]), message('m7', 'M7', 'end'), end]
  async function timed(offsets: number[], extra: Partial<Job> = {}) {
    const p = await scenario(sequence); const d = await scenario(destination)
    const first = start({ ...p.job, action: 'dispatch', text: p.keyword, ...extra })
    await until(async () => (await sends(p.job.contact)).length >= 1)
    const started = Date.now()
    await Promise.all(offsets.map(async (offset) => {
      await new Promise((r) => setTimeout(r, Math.max(0, started + offset * 1000 - Date.now())))
      await start({ ...p.job, action: 'dispatch', text: d.keyword })
    }))
    return { job: p.job, first }
  }
  /** Seconds from the message being stored to each destination send, in order. */
  const waits = async (contact: string) => (await rows<{ s: number }>(`
    with q as (select created_at, row_number() over (order by seq) n from public.flow_inbound_queue where contact_id='${contact}'),
         x as (select at, row_number() over (order by id) n from public.qa_sends where contact_id='${contact}' and body='DEST')
    select round(extract(epoch from (x.at - q.created_at))::numeric, 1)::float8 as s from q join x using (n) order by n`)).map((r) => r.s)
  const summary = (label: string, values: number[]) => {
    const v = [...values].sort((a, b) => a - b)
    const at = (p: number) => v[Math.max(0, Math.ceil(p * v.length) - 1)]
    console.log(`FLOW-TIMING ${label}: n=${v.length} median=${at(0.5)}s p75=${at(0.75)}s p90=${at(0.9)}s max_observed=${v[v.length - 1]}s all=${v.join(',')}`)
  }
  const inOrderOnce = async (contact: string, destinations: number) => {
    const sent = await sends(contact)
    expect(sent).toEqual(['M1', 'M2', 'M3', 'M4', 'M5', 'M6', 'M7', ...Array(destinations).fill('DEST')])
  }

  it('timing: one message arriving at different moments of the sequence', async () => {
    const all: number[] = []
    for (let round = 0; round < 5; round++) {
      await Promise.all([0, 1, 2, 3].map(async (lane) => {
        const run = await timed([1 + (round * 4 + lane) * 1.2]) // last one early enough to still find the sequence sending
        await run.first
        await inOrderOnce(run.job.contact, 1)
        all.push(...await waits(run.job.contact))
      }))
    }
    expect(all).toHaveLength(20)
    summary('single message', all)
  }, 900_000)

  it('timing: three messages piling up behind one sequence', async () => {
    const all: number[] = []
    await Promise.all([0, 1, 2].map(async (lane) => {
      const run = await timed([3 + lane, 12 + lane, 21 + lane])
      await run.first
      await inOrderOnce(run.job.contact, 3)
      all.push(...await waits(run.job.contact))
    }))
    expect(all).toHaveLength(9)
    summary('accumulated', all)
  }, 300_000)

  it('timing: the process holding the contact dies; the queue is picked up after its lease', async () => {
    const run = await timed([2], { holdAt: 1, dieAt: 1 })
    await open(run.job.contact)
    expect(await run.first).toBeNull()
    await until_(async () => { await start({ ...run.job, action: 'drain' }); return (await sends(run.job.contact)).includes('DEST') })
    expect(await sends(run.job.contact)).toEqual(['M1', 'DEST'])
    summary('holder died (90 s lease, drain retried every few seconds; in production add up to one cron interval)', await waits(run.job.contact))
  }, 300_000)

  async function until_(condition: () => Promise<boolean>) {
    for (let i = 0; i < 60; i += 1) { if (await condition()) return; await new Promise((r) => setTimeout(r, 3_000)) }
    throw new Error('condition never met')
  }

  it('only the service role can read the queue', async () => {
    expect(await psql(`select has_table_privilege('authenticated','public.flow_inbound_queue','select')::text || has_table_privilege('anon','public.flow_inbound_queue','insert')::text`)).toBe('falsefalse')
  })
})
