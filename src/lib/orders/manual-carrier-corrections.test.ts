import { describe, expect, it, vi } from 'vitest'
import type { SupabaseClient } from '@supabase/supabase-js'
import type { LogisticsCaller } from '@/lib/orders/logistics/access'
import {
  normalizeCorrectionReason, restartManualCarrierPackaging, withdrawManualCarrierDocument,
} from './manual-carrier-corrections'
import {
  correctionRejected, packagingRestartMessage, receiptWithdrawMessage,
} from './manual-carrier-error-messages'

const A = '11111111-1111-4111-8111-111111111111'
const O = '22222222-2222-4222-8222-222222222222'
const D = '33333333-3333-4333-8333-333333333333'
const ctx = { accountId: A, userId: '44444444-4444-4444-8444-444444444444', supabase: {}, role: 'agent' } as unknown as LogisticsCaller
const adminWith = (result: { data?: unknown; error?: { code?: string } | null }) => {
  const rpc = vi.fn().mockResolvedValue({ data: result.data ?? null, error: result.error ?? null })
  return { admin: { rpc } as unknown as SupabaseClient, rpc }
}

describe('correction reason', () => {
  it('accepts a trimmed 1..500 char reason and rejects empty, long and control characters', () => {
    expect(normalizeCorrectionReason('  Boleta de otro pedido ')).toBe('Boleta de otro pedido')
    expect(normalizeCorrectionReason('   ')).toBeNull()
    expect(normalizeCorrectionReason('x'.repeat(501))).toBeNull()
    expect(normalizeCorrectionReason('x'.repeat(500))).not.toBeNull()
    expect(normalizeCorrectionReason('a\u0000b')).toBeNull()
    expect(normalizeCorrectionReason(undefined)).toBeNull()
  })
})

describe('withdrawManualCarrierDocument', () => {
  it('validates input before touching the database', async () => {
    const { admin, rpc } = adminWith({})
    const base = { orderId: O, documentId: D, acknowledgeSent: false }
    expect(await withdrawManualCarrierDocument(ctx, admin, { ...base, orderId: 'x', requestKey: 'k1', reason: 'ok' })).toMatchObject({ ok: false, status: 400 })
    expect(await withdrawManualCarrierDocument(ctx, admin, { ...base, requestKey: 'bad key!', reason: 'ok' })).toMatchObject({ ok: false, error: 'invalid_request_key' })
    expect(await withdrawManualCarrierDocument(ctx, admin, { ...base, requestKey: 'k1', reason: '  ' })).toMatchObject({ ok: false, error: 'reason_required' })
    expect(rpc).not.toHaveBeenCalled()
  })
  it('sends only session-derived identity to the RPC and maps outcomes', async () => {
    const { admin, rpc } = adminWith({ data: { ok: true, changed: true, was_sent: false } })
    const out = await withdrawManualCarrierDocument(ctx, admin, { orderId: O, documentId: D, requestKey: 'k1', reason: ' motivo ', acknowledgeSent: false })
    expect(out).toMatchObject({ ok: true, body: { status: 'withdrawn', changed: true, was_sent: false } })
    expect(rpc).toHaveBeenCalledWith('withdraw_manual_carrier_document', {
      p_account: A, p_actor: ctx.userId, p_order: O, p_document: D, p_request_key: 'k1', p_reason: 'motivo', p_ack_sent: false,
    })
  })
  it('a database refusal is a 409 with its reason; not-authorized is 403', async () => {
    const refused = adminWith({ data: { ok: false, reason: 'supervisor_review_required' } })
    expect(await withdrawManualCarrierDocument(ctx, refused.admin, { orderId: O, documentId: D, requestKey: 'k1', reason: 'm', acknowledgeSent: false }))
      .toMatchObject({ ok: false, status: 409, error: 'supervisor_review_required' })
    const denied = adminWith({ error: { code: '42501' } })
    expect(await withdrawManualCarrierDocument(ctx, denied.admin, { orderId: O, documentId: D, requestKey: 'k1', reason: 'm', acknowledgeSent: false }))
      .toMatchObject({ ok: false, status: 403, error: 'not_authorized' })
  })
})

describe('restartManualCarrierPackaging', () => {
  it('requires a reason and a valid key, then maps the outcome', async () => {
    const { admin, rpc } = adminWith({ data: { ok: true, changed: true, had_sent_message: true } })
    expect(await restartManualCarrierPackaging(ctx, admin, { orderId: O, requestKey: 'k', reason: '', acknowledgeSent: false })).toMatchObject({ ok: false, error: 'reason_required' })
    expect(rpc).not.toHaveBeenCalled()
    const out = await restartManualCarrierPackaging(ctx, admin, { orderId: O, requestKey: 'k', reason: 'foto equivocada', acknowledgeSent: true })
    expect(out).toMatchObject({ ok: true, body: { status: 'restarted', had_sent_message: true } })
    expect(rpc).toHaveBeenCalledWith('restart_manual_carrier_packaging', expect.objectContaining({ p_ack_sent: true, p_reason: 'foto equivocada' }))
  })
})

describe('operator messages', () => {
  const f = (status: number, error?: string) => ({ status, body: { error } })
  it('explain the real reason without ids or internals', () => {
    expect(receiptWithdrawMessage(f(409, 'dispatch_unreconciled'))).toContain('envío')
    expect(receiptWithdrawMessage(f(409, 'supervisor_review_required'))).toContain('Supervisor')
    expect(receiptWithdrawMessage(f(409, 'receipt_in_use'))).toContain('embalaje')
    expect(packagingRestartMessage(f(409, 'dispatch_unreconciled'))).toContain('Concílialo')
    expect(packagingRestartMessage(f(409, 'reopen_required'))).toContain('finalizado')
    expect(packagingRestartMessage(f(403, 'manual_packaging_restart_not_enabled'))).toContain('No se cambió')
  })
  it('definite refusals vs uncertain answers', () => {
    expect(correctionRejected(f(409))).toBe(true)
    expect(correctionRejected(f(500))).toBe(false)
    expect(correctionRejected(f(0))).toBe(false)
    expect(receiptWithdrawMessage(f(500))).toContain('Actualiza la pantalla')
    expect(packagingRestartMessage(f(0))).toContain('Actualiza la pantalla')
    expect(receiptWithdrawMessage(f(429))).toContain('minuto')
  })
  it('never leaks identifiers', () => {
    for (const m of [receiptWithdrawMessage(f(409, 'dispatch_unreconciled')), packagingRestartMessage(f(409, 'dispatch_unreconciled'))]) {
      expect(m).not.toMatch(/[0-9a-f]{8}-[0-9a-f]{4}/)
    }
  })
})
