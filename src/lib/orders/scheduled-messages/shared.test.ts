import { afterEach, describe, expect, it } from 'vitest'

import { formatLima, isoToLimaLocal, limaLocalToIso, reasonLabel } from './shared'

const zone = process.env.TZ
afterEach(() => { process.env.TZ = zone })

describe('Lima time', () => {
  it.each(['UTC', 'Asia/Tokyo', 'Europe/Madrid', 'America/Los_Angeles'])('is the same instant with the machine in %s', (tz) => {
    process.env.TZ = tz
    expect(limaLocalToIso('2026-12-24T10:00')).toBe('2026-12-24T15:00:00.000Z')
    expect(isoToLimaLocal('2026-12-24T15:00:00Z')).toBe('2026-12-24T10:00')
    expect(formatLima('2026-12-25T02:30:00Z')).toContain('24')
    expect(formatLima('2026-12-25T02:30:00Z')).toContain('21:30')
  })

  it('refuses what is not a real date and time', () => {
    for (const value of ['', '2026-02-30T10:00', '2026-12-24', '2026-12-24T25:00']) expect(limaLocalToIso(value)).toBeNull()
  })

  it('explains the closed window and the unknown outcome', () => {
    expect(reasonLabel('not_sent', 'window_closed')).toBe('Ventana de WhatsApp cerrada')
    expect(reasonLabel('uncertain', 'send_interrupted')).toContain('Revisa el chat')
  })
})
