import { describe, expect, it } from 'vitest'
import {
  packagingStartMessage, packagingStartRejected, receiptSendMessage, receiptSendNothingSent,
} from './manual-carrier-error-messages'

const f = (status: number, error?: string, extra: Record<string, unknown> = {}) => ({ status, body: { error, ...extra } })

describe('receipt send failures', () => {
  it('disabled feature: says nothing was sent and allows retry', () => {
    const r = f(403, 'manual_receipt_send_not_enabled')
    expect(receiptSendNothingSent(r)).toBe(true)
    expect(receiptSendMessage(r)).toContain('No se envió nada')
    expect(receiptSendMessage(r)).toContain('no está habilitado')
  })
  it('permissions and rate limit are definite rejections', () => {
    expect(receiptSendNothingSent(f(403, 'forbidden'))).toBe(true)
    expect(receiptSendMessage(f(403))).toContain('permiso')
    expect(receiptSendNothingSent(f(429, 'rate_limited'))).toBe(true)
    expect(receiptSendMessage(f(429))).toContain('minuto')
  })
  it('incompatible state and invalid receipt', () => {
    expect(receiptSendMessage(f(409, 'manual_mode_required'))).toContain('seguimiento manual')
    expect(receiptSendMessage(f(404, 'document_not_found'))).toContain('ya no está disponible')
    expect(receiptSendMessage(f(415, 'invalid_document_type'))).toContain('tipo de archivo')
  })
  it('anything that may have reached the provider stays blocked', () => {
    for (const r of [
      f(409, 'send_uncertain', { dispatch_id: 'x' }),
      f(409, 'dispatch_open', { dispatch_id: 'x' }),
      f(409, 'dispatch_record_uncertain', { dispatch_id: 'x' }),
      f(502, 'send_failed', { dispatch_id: 'x' }),
      f(500, 'dispatch_claim_failed'),
      f(500, 'internal_error'),
      { status: 0, body: { error: 'network_error' } },
    ]) expect(receiptSendNothingSent(r)).toBe(false)
  })
  it('pre-claim storage failure is retryable', () => {
    expect(receiptSendNothingSent(f(502, 'document_link_failed'))).toBe(true)
  })
  it('never leaks ids or internal codes', () => {
    for (const r of [f(409, 'send_uncertain', { dispatch_id: 'abc-123' }), f(500, 'internal_error'), f(403, 'manual_receipt_send_not_enabled')]) {
      const text = receiptSendMessage(r)
      expect(text).not.toMatch(/abc-123|internal_error|_not_enabled|[0-9a-f]{8}-/)
    }
  })
  it('unknown uncertain failures keep the original no-resend wording', () => {
    expect(receiptSendMessage(f(500, 'internal_error'))).toContain('no se reenviará automáticamente')
  })
})

describe('packaging start failures', () => {
  it('maps each documented rejection', () => {
    expect(packagingStartMessage(f(403, 'manual_packaging_not_enabled'))).toContain('no está habilitado')
    expect(packagingStartMessage(f(409, 'manual_mode_required'))).toContain('seguimiento manual')
    expect(packagingStartMessage(f(409, 'shalom_shipment_exists'))).toContain('Shalom')
    expect(packagingStartMessage(f(409, 'manual_receipt_required'))).toContain('boleta')
    expect(packagingStartMessage(f(409, 'packaging_already_started'))).toContain('otra boleta')
    expect(packagingStartMessage(f(400, 'invalid_receipt_document_id'))).toContain('válida')
    expect(packagingStartMessage(f(404, 'not_found'))).toContain('No tienes acceso')
    expect(packagingStartMessage(f(403))).toContain('permiso')
    expect(packagingStartMessage(f(429))).toContain('minuto')
  })
  it('4xx is a definite rejection; 5xx and network are not', () => {
    expect(packagingStartRejected(f(403))).toBe(true)
    expect(packagingStartRejected(f(409))).toBe(true)
    expect(packagingStartRejected(f(500, 'internal_error'))).toBe(false)
    expect(packagingStartRejected({ status: 0 })).toBe(false)
    expect(packagingStartMessage(f(500, 'internal_error'))).toContain('Revisa el estado del pedido')
  })
})
