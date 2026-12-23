// The accepted audio files, recognised by their bytes (never by the name or the type the browser declares).
import { inspectVoiceNote } from '@/lib/media/voice-note'
import { prepareVoiceNote } from '@/lib/media/voice-note-prepare'

export interface AcceptedAudio {
  bytes: Uint8Array
  mime: 'audio/ogg' | 'audio/mpeg' | 'audio/aac' | 'audio/mp4' | 'audio/amr'
  extension: 'ogg' | 'mp3' | 'aac' | 'm4a' | 'amr'
  /** Sent as a WhatsApp voice note (mono Ogg/Opus) rather than as an audio file. */
  voice: boolean
}

const ascii = (bytes: Uint8Array, at: number, text: string) => [...text].every((c, i) => bytes[at + i] === c.charCodeAt(0))

export function acceptAudio(input: Uint8Array): AcceptedAudio | null {
  if (input.length < 12) return null
  if (ascii(input, 0, 'OggS')) {
    // WhatsApp accepts Ogg only as mono Opus, so anything else is refused here instead of failing at send time.
    const prepared = prepareVoiceNote(input)
    if (!prepared.ok || !inspectVoiceNote(prepared.bytes).ok) return null
    return { bytes: prepared.bytes, mime: 'audio/ogg', extension: 'ogg', voice: true }
  }
  if (ascii(input, 4, 'ftyp')) return { bytes: input, mime: 'audio/mp4', extension: 'm4a', voice: false }
  if (ascii(input, 0, '#!AMR')) return { bytes: input, mime: 'audio/amr', extension: 'amr', voice: false }
  if (ascii(input, 0, 'ID3')) return { bytes: input, mime: 'audio/mpeg', extension: 'mp3', voice: false }
  // MPEG frame sync: layer bits 00 is AAC (ADTS), layer III is MP3.
  if (input[0] === 0xff && (input[1] & 0xf6) === 0xf0) return { bytes: input, mime: 'audio/aac', extension: 'aac', voice: false }
  if (input[0] === 0xff && (input[1] & 0xe6) === 0xe2) return { bytes: input, mime: 'audio/mpeg', extension: 'mp3', voice: false }
  return null
}
