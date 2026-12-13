import { createHash } from 'node:crypto'
import { readFileSync, readdirSync } from 'node:fs'
import { resolve } from 'node:path'
import { describe, expect, it } from 'vitest'

describe('Olva and Shalom migration parity', () => {
  it('keeps distinct versions and the unchanged Shalom content with an explicit non-executable alias', () => {
    const root = process.cwd()
    const files = readdirSync(resolve(root, 'supabase/migrations')).filter(f => f.endsWith('.sql'))
    const versions = files.map(f => f.split('_')[0])
    expect(new Set(versions).size).toBe(versions.length)
    const aliases = JSON.parse(readFileSync(resolve(root, 'supabase/release/migration-version-aliases.json'), 'utf8'))
    expect(aliases.aliases).toHaveLength(1)
    const alias = aliases.aliases[0]
    expect(alias).toMatchObject({ canonical_version: '20261224000002', reported_production_version: '20261224000000', automatic_apply: false })
    expect(files).toContain('20261224000000_manual_receipt_withdrawal.sql')
    expect(files).toContain('20261224000001_manual_packaging_restart.sql')
    expect(files).toContain(alias.canonical_file)
    expect(alias.canonical_file.startsWith(alias.canonical_version + '_')).toBe(true)
    const body = readFileSync(resolve(root, 'supabase/migrations', alias.canonical_file))
    expect(createHash('sha256').update(body).digest('hex')).toBe(alias.sha256)
    expect(alias.sha256).toBe('adffc0cc8b749b1c4560863899a539f953f7250c400f7f5e5cde6fd768c8a43f')
  })
})
