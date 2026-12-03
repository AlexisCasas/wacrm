// F3-QA-VISUAL-01: browser smoke against ONLY disposable, loopback Supabase/app.
// No real accounts or messages. Do not log authentication cookies or service keys.
import fs from 'node:fs/promises'
import path from 'node:path'
import { createServerClient } from '@supabase/ssr'
import { chromium } from 'playwright'
import * as qaEnvironment from '../../src/lib/orders/logistics/test-support/qa-env.ts'

// Node/tsx may expose compiled TypeScript as CommonJS (default) or ESM (named).
// Keep this test-only import compatible without changing application modules.
const createWorld = qaEnvironment.createWorld ?? qaEnvironment.default?.createWorld
if (typeof createWorld !== 'function') throw new Error('F3 QA fixture createWorld is unavailable')

const APP = 'http://127.0.0.1:3000'
if (process.env.APP_URL !== APP || process.env.LOCAL_URL !== 'http://127.0.0.1:55321' ||
    !process.env.LOCAL_ANON || !process.env.LOCAL_SERVICE || process.env.F3_BROWSER_REQUIRED !== '1') {
  throw new Error('F3 browser QA requires disposable loopback stack and explicit gate')
}
const output = path.resolve(process.env.RUNNER_TEMP || '/tmp', 'f3-browser-evidence')
await fs.mkdir(output, { recursive: true })
let w
let browser
let currentStage = 'startup'
const routes = [
  { name: 'audit', path: '/logistics-audit', api: '/api/orders/incidents' },
  { name: 'no-pickup', path: '/logistics-audit/no-pickup', api: '/api/orders/incidents', type: 'AUD-10' },
  { name: 'late-cancellations', path: '/logistics-audit/late-cancellations', api: '/api/orders/late-cancellations' },
  { name: 'candidates', path: '/logistics-audit/candidates', api: '/api/orders/recovery-candidates' },
]
function ensure(ok, reason) { if (!ok) throw new Error(reason) }

async function cookieSession(actor) {
  const jar = new Map()
  const client = createServerClient(process.env.LOCAL_URL, process.env.LOCAL_ANON, {
    cookies: {
      getAll: () => [...jar].map(([name, value]) => ({ name, value })),
      setAll: (list) => list.forEach(({ name, value }) => value ? jar.set(name, value) : jar.delete(name)),
    },
  })
  const { error } = await client.auth.signInWithPassword({ email: actor.email, password: actor.password })
  if (error || !jar.size) throw new Error('cannot establish synthetic QA session')
  return [...jar].map(([name, value]) => ({ name, value, url: APP }))
}

async function contextFor(actor, width) {
  const ctx = await browser.newContext({ viewport: { width, height: 850 }, reducedMotion: 'reduce' })
  await ctx.addCookies(await cookieSession(actor))
  return ctx
}

async function smoke(role, actor, width) {
  const ctx = await contextFor(actor, width)
  const page = await ctx.newPage()
  let activeRoute = 'initialization'
  const network = []
  const record = (event, request, status) => {
    try {
      const url = new URL(request.url())
      if (url.origin !== APP) return
      // Only method, pathname, status and a bounded failure kind; never log cookies, query strings or headers.
      network.push([event, request.method(), url.pathname, status].filter(v => v !== undefined).join(' '))
      if (network.length > 30) network.shift()
    } catch { /* diagnostics must never affect the test */ }
  }
  page.on('request', req => record('REQUEST', req))
  page.on('response', res => record('RESPONSE', res.request(), res.status()))
  page.on('requestfailed', req => record('FAILED', req, req.failure()?.errorText?.slice(0, 70) ?? 'unknown'))
  const errors = []
  try {
    page.on('pageerror', e => errors.push(e.message.slice(0, 220)))
    for (const route of routes) {
      activeRoute = route.name
      currentStage = role + '/' + width + '/' + route.name + '/navigate'
      console.log('BROWSER_STAGE ' + currentStage)
      const responsePromise = page.waitForResponse(resp => {
        try {
          const u = new URL(resp.url())
          return u.origin === APP && u.pathname === route.api &&
            (route.api !== '/api/orders/incidents' || u.pathname === route.api) &&
            (route.type === undefined || u.searchParams.get('type') === route.type) &&
            resp.request().method() === 'GET'
        } catch { return false }
      }, { timeout: 35000 })
      const navigation = await page.goto(APP + route.path, { waitUntil: 'domcontentloaded', timeout: 35000 })
      ensure(navigation && navigation.status() === 200, role + ' ' + route.name + ': document status')
      currentStage = role + '/' + width + '/' + route.name + '/api-response'
      const response = await responsePromise
      ensure(response.status() === 200, role + ' ' + route.name + ': API status ' + response.status())
      currentStage = role + '/' + width + '/' + route.name + '/route'
      ensure(new URL(page.url()).pathname === route.path, role + ' ' + route.name + ': redirected to ' + new URL(page.url()).pathname)
      await page.waitForTimeout(500)
      ensure((await page.locator('body').innerText()).length > 50, role + ' ' + route.name + ': blank page')
      currentStage = role + '/' + width + '/' + route.name + '/layout'
      // A deliberately wide table must scroll inside its card, not drag the
      // whole mobile page. documentElement.scrollWidth alone also counts
      // clipped descendants, so measure actual user-visible scroll behaviour.
      const size = await page.evaluate(() => {
        const viewport = window.innerWidth
        const section = document.querySelector('main > section')
        const table = section?.querySelector('table')
        const tableScroller = table?.closest('[data-slot="card-content"]')
        const sectionWidth = section?.getBoundingClientRect().width ?? null
        const originalPageX = window.scrollX
        window.scrollTo(500, window.scrollY)
        const pageScrollX = window.scrollX
        window.scrollTo(originalPageX, window.scrollY)
        let tableScrollX = null
        let tableClientWidth = null
        let tableScrollWidth = null
        if (tableScroller) {
          tableClientWidth = tableScroller.clientWidth
          tableScrollWidth = tableScroller.scrollWidth
          const initial = tableScroller.scrollLeft
          tableScroller.scrollLeft = 250
          tableScrollX = tableScroller.scrollLeft
          tableScroller.scrollLeft = initial
        }
        return {
          viewport, documentScrollWidth: document.documentElement.scrollWidth,
          sectionWidth, pageScrollX, tableClientWidth, tableScrollWidth, tableScrollX,
        }
      })
      console.log('BROWSER_LAYOUT ' + role + '/' + width + '/' + route.name + '=' + JSON.stringify(size))
      ensure(size.sectionWidth !== null && size.sectionWidth <= size.viewport + 4,
        role + ' ' + route.name + ': content exceeds viewport ' + JSON.stringify(size))
      ensure(size.pageScrollX <= 4,
        role + ' ' + route.name + ': page scrolls horizontally ' + JSON.stringify(size))
      if (size.tableScrollWidth !== null && size.tableScrollWidth > size.tableClientWidth + 4) {
        ensure(size.tableScrollX > 0,
          role + ' ' + route.name + ': wide table cannot scroll internally ' + JSON.stringify(size))
      }
      await page.screenshot({ path: path.join(output, role + '-' + width + '-' + route.name + '.png'), fullPage: true, animations: 'disabled' })
      console.log('BROWSER_PASS role=' + role + ' viewport=' + width + ' route=' + route.path)
    }
    ensure(errors.length === 0, role + ' uncaught errors: ' + JSON.stringify(errors))
  } catch (error) {
    // Read-only QA diagnostics. All values come from the disposable localhost app.
    // Do not log request/response bodies, tokens, cookie values, headers or query strings.
    let pathname = 'unavailable'
    try { pathname = new URL(page.url()).pathname } catch {}
    console.error('BROWSER_DIAGNOSTIC route=' + activeRoute + ' pathname=' + pathname)
    console.error('BROWSER_DIAGNOSTIC pageerror_count=' + errors.length)
    console.error('BROWSER_DIAGNOSTIC network=' + JSON.stringify(network))
    try {
      const access = await ctx.request.get(APP + '/api/orders/incidents/access', { timeout: 5000 })
      console.error('BROWSER_DIAGNOSTIC access_status=' + access.status())
    } catch (probeError) {
      console.error('BROWSER_DIAGNOSTIC access_probe_failed=' + (probeError instanceof Error ? probeError.name : 'unknown'))
    }
    try {
      await page.screenshot({ path: path.join(output, 'failure-' + role + '-' + width + '-' + activeRoute + '.png'), fullPage: true, animations: 'disabled', timeout: 5000 })
    } catch { /* avoid masking the original failure */ }
    throw error
  } finally { await ctx.close() }
}

async function denied(role, actor) {
  currentStage = role + '/denied'
  console.log('BROWSER_STAGE ' + currentStage)
  const ctx = await contextFor(actor, 1280)
  try {
    const page = await ctx.newPage()
    await page.goto(APP + '/logistics-audit', { waitUntil: 'domcontentloaded' })
    const res = await ctx.request.get(APP + '/api/orders/incidents/access')
    ensure(res.status() === 200 || res.status() === 403, role + ': access endpoint status')
    const body = await res.json()
    ensure(body.inbox !== true, role + ': inbox must not be exposed')
    const listing = await ctx.request.get(APP + '/api/orders/incidents')
    ensure(listing.status() !== 200, role + ': incidents unexpectedly exposed')
    console.log('BROWSER_DENIED_PASS role=' + role)
  } finally { await ctx.close() }
}

try {
  currentStage = 'create-synthetic-world'
  console.log('BROWSER_STAGE ' + currentStage)
  w = await createWorld()
  for (const account_id of [w.acc, w.accForeign]) {
    const { error } = await w.admin.from('logistics_incident_settings').insert({ account_id, enabled: true })
    if (error) throw new Error('synthetic feature switch fixture failed')
    // These F3 modules are independently disabled by default. Enable them only
    // on the disposable synthetic accounts, without changing production defaults.
    const { error: lateError } = await w.admin.from('late_cancellation_settings')
      .upsert({ account_id, requests_enabled: true }, { onConflict: 'account_id' })
    if (lateError) throw new Error('synthetic late-cancellation switch fixture failed: ' + lateError.code)
    const { error: recoveryError } = await w.admin.from('recovery_candidate_settings')
      .upsert({ account_id, identification_enabled: true }, { onConflict: 'account_id' })
    if (recoveryError) throw new Error('synthetic recovery-candidate switch fixture failed: ' + recoveryError.code)
  }
  const orderId = await w.mkOrder(w.acc, 'visual', { customer_name: 'Cliente QA Sintetico' })
  const { error } = await w.admin.rpc('create_logistics_incident', {
    p_account: w.acc, p_actor: w.sup.id, p_request_key: 'qa-visual-aud10',
    p_type: 'AUD-10', p_subject_kind: 'order', p_subject_id: orderId, p_cause_key: 'visual_aud10',
  })
  if (error) throw new Error('synthetic AUD-10 seed failed: ' + error.code)
  currentStage = 'launch-chromium'
  console.log('BROWSER_STAGE ' + currentStage)
  browser = await chromium.launch({ headless: true })
  for (const [role, actor] of [['supervisor', w.sup], ['logistics', w.logi]]) {
    for (const width of [1440, 375]) await smoke(role, actor, width)
  }
  for (const [role, actor] of [['commercial', w.comm], ['viewer', w.viewer]]) await denied(role, actor)
  console.log('F3_BROWSER_SMOKE=PASS (browser only; business rules and hands-on review remain pending)')
} catch (error) {
  // Only a step identifier and diagnostic message; never store tokens or cookies.
  const detail = 'F3_BROWSER_SMOKE=FAIL stage=' + currentStage + '\n' +
    'error=' + String(error instanceof Error ? error.message : error).slice(0, 500) + '\n'
  console.error(detail)
  await fs.writeFile(path.join(output, 'failure-summary.txt'), detail)
  throw error
} finally {
  if (browser) await browser.close()
  if (w) await w.dispose()
}
