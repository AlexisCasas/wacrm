import { describe, expect, it, vi } from 'vitest'

import { recordLateDecision, recordLateNote } from './decision-service'

const ID = '33333333-3333-4333-8333-333333333333'
const ctx = { accountId: 'a', userId: 'u' } as never
const admin = (data: unknown, error: unknown = null) => {
  const rpc = vi.fn(async (_name: string, _args: Record<string, unknown>) => ({ data, error }))
  return { rpc, client: { rpc } as never }
}
const decision = { decision: 'approved', reason: 'motivo', evidence: 'captura', expected_version: 0, request_key: 'decision-key-1' }

describe('late cancellation decisions are records', () => {
  it('takes account and actor from the session and calls one function', async () => {
    const s = admin({ ok: true, version: 1, replayed: false })
    expect(await recordLateDecision(ctx, s.client, ID, decision)).toMatchObject({ status: 201 })
    expect(s.rpc.mock.calls).toEqual([['record_late_cancellation_decision', expect.objectContaining({ p_account: 'a', p_actor: 'u', p_request: ID })]])
  })

  it.each([
    ['an unknown field', { ...decision, refund: true }],
    ['an executing decision', { ...decision, decision: 'execute' }],
    ['no evidence', { ...decision, evidence: ' ' }],
    ['no version', { ...decision, expected_version: undefined }],
  ])('refuses %s before the database', async (_name, body) => {
    const s = admin({ ok: true })
    expect(await recordLateDecision(ctx, s.client, ID, body)).toMatchObject({ status: 400 })
    expect(s.rpc).not.toHaveBeenCalled()
  })

  it.each([
    ['feature_disabled', 'decisions_disabled'],
    ['approver_required', 'approver_required'],
  ])('reports %s from the database as 403', async (message, error) => {
    const s = admin(null, { code: '42501', message })
    expect(await recordLateDecision(ctx, s.client, ID, decision)).toMatchObject({ status: 403, error })
  })

  it('reports a refusal as a conflict', async () => {
    const s = admin({ ok: false, reason: 'advance_decision_required' })
    expect(await recordLateDecision(ctx, s.client, ID, decision)).toMatchObject({ status: 409, error: 'advance_decision_required' })
  })

  it('keeps an observation without deciding anything', async () => {
    const s = admin({ replayed: false })
    expect(await recordLateNote(ctx, s.client, ID, { note_kind: 'observation', note: ' llamar ', request_key: 'note-key-0001' })).toMatchObject({ status: 201 })
    expect(s.rpc.mock.calls[0][0]).toBe('record_late_cancellation_review_note')
    expect(await recordLateNote(ctx, s.client, ID, { note_kind: 'approve', note: 'x', request_key: 'note-key-0002' })).toMatchObject({ status: 400 })
  })
})
