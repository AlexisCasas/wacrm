import { describe, it, expect } from 'vitest'
import { parseLateReviewNote, REVIEW_NOTE_KINDS } from './review-note-input'
describe('F3-03B observation-only input contract', () => {
  it.each(REVIEW_NOTE_KINDS)('accepts explicit review note kind %s', kind => {
    expect(parseLateReviewNote({ note_kind: kind, note: '  Requiere validación  ', request_key: 'note_key_123' }))
      .toEqual({ ok: true, value: { noteKind: kind, note: 'Requiere validación', requestKey: 'note_key_123' } })
  })
  it('fails closed on forbidden approvals, refund fields and actor spoofing', () => {
    for (const input of [
      { note_kind: 'approved', note: 'Aprobado', request_key: 'note_key_123' },
      { note_kind: 'refund', note: 'Transferir' },
      { note_kind: 'observation', note: 'ok', account_id: 'foreign' },
      { note_kind: 'observation', note: 'ok', actor_user_id: 'pretend' },
      { note_kind: 'observation', note: 'ok', can_approve: true },
      { note_kind: 'observation', note: '', },
      { note_kind: 'observation', note: 'x'.repeat(501) },
    ]) expect(parseLateReviewNote(input).ok).toBe(false)
  })
  it('rejects malformed input with no side effects', () => {
    for (const input of [null,[],true,'text',{}, { note_kind: 'observation' }])
      expect(parseLateReviewNote(input).ok).toBe(false)
  })
})
