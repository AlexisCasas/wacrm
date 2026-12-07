import { readFileSync, readdirSync } from 'node:fs'
import { join, relative, resolve } from 'node:path'
import { describe, expect, it } from 'vitest'

// Static safety contract: enumerate ALL newly added manual routes, so a
// future POST endpoint cannot escape review merely by not being in a list.
// No network, database, messages, or provider credentials are accessed.
const root = resolve(process.cwd(), 'src/app/api/orders/logistics')
const featureFlags = new Map<string, string>([
  ['orders/[orderId]/manual-carrier-documents/route.ts', 'WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED'],
  ['orders/[orderId]/manual-carrier-documents/[documentId]/send/route.ts', 'WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED'],
  ['orders/[orderId]/manual-carrier-documents/[documentId]/resolve/route.ts', 'WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED'],
  ['orders/[orderId]/manual-carrier-documents/[documentId]/flag-interrupted/route.ts', 'WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED'],
  ['orders/[orderId]/manual-carrier-documents/[documentId]/cancel-abandoned/route.ts', 'WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED'],
  ['orders/[orderId]/manual-carrier-documents/[documentId]/withdraw/route.ts', 'WACRM_MANUAL_CARRIER_RECEIPT_WITHDRAW_ENABLED'],
  ['orders/[orderId]/manual-packaging/restart/route.ts', 'WACRM_MANUAL_CARRIER_PACKAGING_RESTART_ENABLED'],
  ['orders/[orderId]/manual-packaging/start/route.ts', 'WACRM_MANUAL_CARRIER_PACKAGING_ENABLED'],
  ['orders/[orderId]/manual-packaging/evidence/route.ts', 'WACRM_MANUAL_CARRIER_PACKAGING_ENABLED'],
  ['orders/[orderId]/manual-packaging/confirm/route.ts', 'WACRM_MANUAL_CARRIER_CONFIRM_ENABLED'],
  ['orders/[orderId]/manual-packaging/send/route.ts', 'WACRM_MANUAL_CARRIER_SEND_ENABLED'],
  ['orders/[orderId]/manual-status/route.ts', 'WACRM_MANUAL_CARRIER_STATUS_ENABLED'],
])

const source = (path: string): string => readFileSync(join(root, path), 'utf8')

function routesUnder(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const full = join(dir, entry.name)
    if (entry.isDirectory()) return routesUnder(full)
    return entry.isFile() && entry.name === 'route.ts'
      ? [relative(root, full).replace(/\\/g, '/')]
      : []
  })
}

describe('all manual-carrier write routes are disabled by default', () => {
  it('discovers every manual POST route; future routes cannot silently bypass the checklist', () => {
    const manual = routesUnder(join(root, 'orders', '[orderId]'))
      .filter((path) => /\/manual-(?:carrier|packaging|status)/.test(path))
    const discovered = manual.filter((path) => /export\s+async\s+function\s+POST\s*\(/.test(source(path)))
    expect(discovered.sort()).toEqual([...featureFlags.keys()].sort())
  })

  it.each([...featureFlags.entries()])('%s has global and feature-specific flags before auth', (path, feature) => {
    const contents = source(path)
    const post = contents.indexOf('export async function POST(')
    expect(post).toBeGreaterThanOrEqual(0)
    const handler = contents.slice(post)
    const auth = handler.indexOf('await authorize()')
    expect(auth).toBeGreaterThan(0)
    const beforeAuth = handler.slice(0, auth)
    expect(beforeAuth).toContain("WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true'")
    expect(beforeAuth).toContain(`${feature} !== 'true'`)
    // Whitespace in the API source is irrelevant to the HTTP status check.
    expect(beforeAuth).toMatch(/status\s*:\s*403\b/)
  })

  it('the Supervisor resolution review (GET) is read-only and gated by both server flags before auth', () => {
    const contents = source('orders/[orderId]/manual-carrier-documents/[documentId]/resolution-review/route.ts')
    expect(contents).not.toMatch(/export\s+async\s+function\s+(POST|PUT|PATCH|DELETE)\s*\(/)
    const handler = contents.slice(contents.indexOf('export async function GET('))
    const beforeAuth = handler.slice(0, handler.indexOf('await authorize()'))
    expect(beforeAuth).toContain("WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true'")
    expect(beforeAuth).toContain("WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED !== 'true'")
    expect(beforeAuth).toMatch(/status\s*:\s*403\b/)
    expect(contents).not.toMatch(/sendMessage|sendManualCarrierReceipt|meta-api/)
  })

  it('no resolution route can send a WhatsApp message', () => {
    for (const path of ['resolve', 'flag-interrupted', 'cancel-abandoned', 'resolution-review']) {
      const contents = source(`orders/[orderId]/manual-carrier-documents/[documentId]/${path}/route.ts`)
      expect(contents).not.toMatch(/sendMessage|sendManualCarrierReceipt|sendTemplate|meta-api|whatsapp\/send/)
    }
  })

  it('configure route requires global write gate before auth', () => {
    const contents = source('orders/[orderId]/tracking-mode/configure/route.ts')
    const post = contents.slice(contents.indexOf('export async function POST('))
    expect(post.indexOf('if (!isManualTrackingWriteEnabled())')).toBeGreaterThanOrEqual(0)
    expect(post.indexOf('if (!isManualTrackingWriteEnabled())')).toBeLessThan(post.indexOf('await authorize()'))
    const config = readFileSync(resolve(process.cwd(), 'src/lib/orders/manual-tracking-configuration.ts'), 'utf8')
    expect(config).toContain("process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED === 'true'")
  })

  it('manual document GET is not restricted by an upload flag', () => {
    const contents = source('orders/[orderId]/manual-carrier-documents/route.ts')
    const beforePost = contents.slice(0, contents.indexOf('export async function POST('))
    expect(beforePost).toContain('export async function GET(')
    expect(beforePost).not.toContain('WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED')
  })
})
