import { readFileSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'

// Static safety contract for the NEW manual-carrier write endpoints.
// No services, credentials, API requests, DB or WhatsApp are used.
const guardedPosts: Array<{ path: string; feature: string }> = [
  { path: 'orders/[orderId]/manual-carrier-documents/route.ts', feature: 'WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED' },
  { path: 'orders/[orderId]/manual-carrier-documents/[documentId]/send/route.ts', feature: 'WACRM_MANUAL_CARRIER_RECEIPT_SEND_ENABLED' },
  { path: 'orders/[orderId]/manual-carrier-documents/[documentId]/resolve/route.ts', feature: 'WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED' },
  { path: 'orders/[orderId]/manual-carrier-documents/[documentId]/flag-interrupted/route.ts', feature: 'WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED' },
  { path: 'orders/[orderId]/manual-carrier-documents/[documentId]/cancel-abandoned/route.ts', feature: 'WACRM_MANUAL_CARRIER_RECEIPT_RESOLUTION_ENABLED' },
  { path: 'orders/[orderId]/manual-packaging/start/route.ts', feature: 'WACRM_MANUAL_CARRIER_PACKAGING_ENABLED' },
  { path: 'orders/[orderId]/manual-packaging/send/route.ts', feature: 'WACRM_MANUAL_CARRIER_SEND_ENABLED' },
  { path: 'orders/[orderId]/manual-status/route.ts', feature: 'WACRM_MANUAL_CARRIER_STATUS_ENABLED' },
]

function source(path: string): string {
  return readFileSync(resolve(process.cwd(), 'src/app/api/orders/logistics', path), 'utf8')
}

describe('all manual-carrier write routes are disabled by default', () => {
  it.each(guardedPosts)('$path has global and feature-specific flags before auth', ({ path, feature }) => {
    const contents = source(path)
    const post = contents.indexOf('export async function POST(')
    expect(post).toBeGreaterThanOrEqual(0)
    const handler = contents.slice(post)
    const auth = handler.indexOf('await authorize()')
    expect(auth).toBeGreaterThan(0)
    const beforeAuth = handler.slice(0, auth)
    expect(beforeAuth).toContain("WACRM_MANUAL_CARRIER_WRITE_ENABLED !== 'true'")
    expect(beforeAuth).toContain(`${feature} !== 'true'`)
    expect(beforeAuth).toContain('status: 403')
  })

  it('configure route requires the global manual feature check before auth', () => {
    const contents = source('orders/[orderId]/tracking-mode/configure/route.ts')
    const post = contents.slice(contents.indexOf('export async function POST('))
    expect(post.indexOf('if (!isManualTrackingWriteEnabled())')).toBeGreaterThanOrEqual(0)
    expect(post.indexOf('if (!isManualTrackingWriteEnabled())')).toBeLessThan(post.indexOf('await authorize()'))
    const config = readFileSync(resolve(process.cwd(), 'src/lib/orders/manual-tracking-configuration.ts'), 'utf8')
    expect(config).toContain("process.env.WACRM_MANUAL_CARRIER_WRITE_ENABLED === 'true'")
  })

  it('the manual upload GET remains independent of write gates', () => {
    const contents = source('orders/[orderId]/manual-carrier-documents/route.ts')
    const beforePost = contents.slice(0, contents.indexOf('export async function POST('))
    expect(beforePost).toContain('export async function GET(')
    expect(beforePost).not.toContain('WACRM_MANUAL_CARRIER_RECEIPT_UPLOAD_ENABLED')
  })
})
