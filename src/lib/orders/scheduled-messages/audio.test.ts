import { describe, expect, it } from 'vitest'

import { buildOggOpus } from '@/lib/media/test-support/ogg-fixture'
import { acceptAudio } from './audio'

const bytes = (...head: (number | string)[]) => new Uint8Array([...head.flatMap((h) => (typeof h === 'string' ? [...Buffer.from(h)] : [h])), ...new Array(16).fill(0)])

describe('acceptAudio', () => {
  it('a mono Ogg/Opus is a voice note; stereo Ogg is refused', () => {
    expect(acceptAudio(buildOggOpus())).toMatchObject({ mime: 'audio/ogg', voice: true })
    expect(acceptAudio(buildOggOpus({ channels: 2 }))).toBeNull()
  })

  it('recognises the audio files by their bytes', () => {
    expect(acceptAudio(bytes('ID3'))).toMatchObject({ mime: 'audio/mpeg', voice: false })
    expect(acceptAudio(bytes(0xff, 0xfb))).toMatchObject({ mime: 'audio/mpeg' })
    expect(acceptAudio(bytes(0xff, 0xf1))).toMatchObject({ mime: 'audio/aac' })
    expect(acceptAudio(bytes(0, 0, 0, 24, 'ftypM4A '))).toMatchObject({ mime: 'audio/mp4' })
    expect(acceptAudio(bytes('#!AMR'))).toMatchObject({ mime: 'audio/amr' })
    expect(acceptAudio(bytes('%PDF-1.7'))).toBeNull()
    expect(acceptAudio(new Uint8Array(3))).toBeNull()
  })
})
