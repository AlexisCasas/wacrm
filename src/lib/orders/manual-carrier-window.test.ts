import { describe, expect, it } from 'vitest'
import { manualReceiptWindowIsOpen } from './manual-carrier-window'
import { receiptSendNothingSent, receiptSendMessage } from './manual-carrier-error-messages'

const now = Date.parse('2026-12-08T02:22:00.000Z')
const ago = (ms: number) => new Date(now - ms).toISOString()

describe('Olva ordinary-media 24-hour customer window', () => {
  it('accepts recent customer replies with a safety margin', () => {
    expect(manualReceiptWindowIsOpen(ago(60_000), now)).toBe(true)
    expect(manualReceiptWindowIsOpen(ago((24 * 60 - 6) * 60_000), now)).toBe(true)
  })
  it('fails closed on expired and borderline windows', () => {
    expect(manualReceiptWindowIsOpen(ago((24 * 60 - 5) * 60_000), now)).toBe(false)
    expect(manualReceiptWindowIsOpen(ago(24 * 60 * 60_000), now)).toBe(false)
    expect(manualReceiptWindowIsOpen(ago(72 * 60 * 60_000), now)).toBe(false)
  })
  it('fails closed when the inbound timestamp cannot be trusted', () => {
    expect(manualReceiptWindowIsOpen(null, now)).toBe(false)
    expect(manualReceiptWindowIsOpen('not-a-date', now)).toBe(false)
    expect(manualReceiptWindowIsOpen(new Date(now + 1000).toISOString(), now)).toBe(false)
  })
  it('allows a safe retry when the read-only window lookup failed', () => {
    const failure = {status:503,body:{error:'customer_service_window_unavailable'}}
    expect(receiptSendNothingSent(failure)).toBe(true)
    expect(receiptSendMessage(failure)).toMatch(/No se pudo verificar/)
  })
  it('never masks an uncertain dispatch as a safe retry', () => {
    expect(receiptSendNothingSent({
      status:503,body:{error:'customer_service_window_unavailable',dispatch_id:'synthetic'},
    })).toBe(false)
  })
})
