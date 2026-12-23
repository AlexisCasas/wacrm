import { NextResponse } from 'next/server'

import { MAX_AUDIO_BYTES } from './shared'

/** The multipart body of create / edit, or the error to answer. */
export async function readScheduleForm(request: Request): Promise<{ ok: true; form: FormData; audio: Uint8Array | null; text: (name: string) => string } | { ok: false; response: NextResponse }> {
  const reject = (error: string, status: number) => ({ ok: false as const, response: NextResponse.json({ error }, { status }) })
  const declared = Number(request.headers.get('content-length') ?? 0)
  if (Number.isFinite(declared) && declared > MAX_AUDIO_BYTES + 64 * 1024) return reject('audio_too_large', 413)
  let form: FormData
  try {
    form = await request.formData()
  } catch {
    return reject('invalid_form', 400)
  }
  const file = form.get('audio')
  if (file instanceof File && file.size > MAX_AUDIO_BYTES) return reject('audio_too_large', 413)
  const audio = file instanceof File ? new Uint8Array(await file.arrayBuffer()) : null
  return { ok: true, form, audio, text: (name) => { const v = form.get(name); return typeof v === 'string' ? v : '' } }
}
