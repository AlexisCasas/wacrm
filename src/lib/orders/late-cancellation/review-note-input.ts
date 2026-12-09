// F3-03B: strict, pure shape validation only. This is NOT a write endpoint.
// Review notes cannot authorize cancellation, refund or inventory movement.
export const REVIEW_NOTE_KINDS = ['observation','financial_followup','physical_followup','needs_clarification'] as const
export type ReviewNoteKind = (typeof REVIEW_NOTE_KINDS)[number]
export interface ReviewNoteInput { noteKind: ReviewNoteKind; note: string; requestKey: string }
export function parseLateReviewNote(input: unknown):
  | { ok: true; value: ReviewNoteInput }
  | { ok: false; reason: 'invalid_body' | 'invalid_kind' | 'invalid_note' } {
  if (!input || typeof input !== 'object' || Array.isArray(input)) return { ok: false, reason: 'invalid_body' }
  const body = input as Record<string, unknown>
  if (Object.keys(body).some(k => k !== 'note_kind' && k !== 'note' && k !== 'request_key')) return { ok: false, reason: 'invalid_body' }
  if (typeof body.note_kind !== 'string' ||
      !(REVIEW_NOTE_KINDS as readonly string[]).includes(body.note_kind)) return { ok: false, reason: 'invalid_kind' }
  if (typeof body.note !== 'string' || body.note.trim().length < 1 || body.note.trim().length > 500)
    return { ok: false, reason: 'invalid_note' }
  if (typeof body.request_key !== 'string' || !/^[A-Za-z0-9_-]{8,100}$/.test(body.request_key))
    return { ok: false, reason: 'invalid_body' }
  return { ok: true, value: { noteKind: body.note_kind as ReviewNoteKind, note: body.note.trim(), requestKey: body.request_key } }
}
