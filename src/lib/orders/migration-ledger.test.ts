// @vitest-environment node
import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { afterEach, beforeEach, describe, expect, it } from 'vitest'

let root: string
let ledger: string
const orig = '20261224000000_shalom_historical_silent_initial.sql'
const canonical = '20261224000002_shalom_historical_silent_initial.sql'
const olva = '20261224000000_manual_receipt_withdrawal.sql'
const applied = (file: string) => file.replace(/\.sql$/, '.applied')
const origHash = 'adffc0cc8b749b1c4560863899a539f953f7250c400f7f5e5cde6fd768c8a43f'
const olvaHash = 'cd2bc36587fe3578d5fb8e8f5d7cb993f7aeda5b30c1b33b79ee370851f7e15f'
const record = (file: string, hash: string) => `migration: supabase/migrations/${file}\nsha256: ${hash}\n`
const write = (name: string, body: string) => writeFileSync(join(ledger, name), body)
const run = (cmd: string) => execFileSync(process.execPath, [join(root, 'scripts/release/migration-ledger.cjs'), cmd, ledger], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
const fails = (cmd: string) => { try { run(cmd); return '' } catch (e) { const err = e as { status: number; stderr: string }; expect(err.status).toBe(2); return String(err.stderr) } }

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), 'wacrm-ledger-'))
  ledger = join(root, 'applied')
  for (const dir of ['scripts/release', 'supabase/release', 'supabase/migrations', 'applied']) mkdirSync(join(root, dir), { recursive: true })
  writeFileSync(join(root, 'scripts/release/migration-ledger.cjs'), readFileSync(resolve('scripts/release/migration-ledger.cjs')))
  writeFileSync(join(root, 'supabase/migrations', canonical), readFileSync(resolve('supabase/migrations', canonical)))
  writeFileSync(join(root, 'supabase/release/migration-version-aliases.json'), readFileSync(resolve('supabase/release/migration-version-aliases.json')))
  writeFileSync(join(root, 'supabase/release/other-carriers-migration-manifest.json'), readFileSync(resolve('supabase/release/other-carriers-migration-manifest.json')))
  writeFileSync(join(root, 'supabase/release/migration-manifest.json'), JSON.stringify({ production_baseline: [], release_migrations: [{ order: 1, new_version: '20261224000000', new_file: olva, sha256: olvaHash }] }))
  write(applied(orig), record(orig, origHash))
  write(applied(olva), record(olva, olvaHash))
  write(applied(canonical), record(canonical, origHash) + `record_type: ALIAS (no SQL was executed for this record)\nalias_of: ${applied(orig)}\nexecuted_as: supabase/migrations/${orig}\n`)
})
afterEach(() => rmSync(root, { recursive: true, force: true }))

describe('migration ledger preserves shared-version records', () => {
  it('finds Olva and Shalom independently and verifies the alias with both filenames', () => {
    expect(run('plan')).toContain('nothing to apply')
    expect(run('plan')).toContain('aliases are NOT planned')
    const out = run('audit-records')
    expect(out).toContain(applied(orig))
    expect(out).toContain(applied(olva))
    expect(out).toContain('3 records across 2 versions')
    expect(out).toContain('ALIAS VERIFIED')
    expect(out).toContain('live database was not inspected')
  })
  it('does not accept missing alias, mismatched original or invalid provenance', () => {
    rmSync(join(ledger, applied(canonical)))
    expect(fails('plan')).toContain('ambiguous')
    expect(fails('audit-records')).toContain('ALIAS MISSING OR INVALID')
    write(applied(canonical), record(canonical, origHash) + `record_type: ALIAS\nalias_of: wrong.applied\nexecuted_as: supabase/migrations/${orig}\n`)
    expect(fails('plan')).toContain('ambiguous')
    expect(fails('audit-records')).toContain('ALIAS MISSING OR INVALID')
  })
  it('refuses a wrong, missing or duplicate hash rather than hiding it', () => {
    write(applied(olva), record(olva, origHash))
    expect(fails('plan')).toContain('DIFFERENT sha256')
    write(applied(olva), record(olva, olvaHash) + `sha256: ${olvaHash}\n`)
    expect(fails('plan')).toContain('duplicate')
    write(applied(orig), record(orig, olvaHash))
    expect(fails('audit-records')).toContain('ALIAS MISSING OR INVALID')
  })
  it('fails closed when another unrelated record shares the version', () => {
    write('20261224000000_unexpected.applied', record('20261224000000_unexpected.sql', olvaHash))
    expect(fails('plan')).toContain('ambiguous additional records')
    expect(fails('audit-records')).toContain('SHARED VERSION INVALID OR UNRECOGNIZED')
  })
  it('does not mark a missing release migration applied because another file shares its version', () => {
    rmSync(join(ledger, applied(olva)))
    expect(fails('plan')).toContain(`expected ${applied(olva)}`)
  })
  it('checks provenance before treating an alias as an applied planned migration', () => {
    const manifest = { production_baseline: [], release_migrations: [{ order: 1, new_version: '20261224000002', new_file: canonical, sha256: origHash }] }
    writeFileSync(join(root, 'supabase/release/migration-manifest.json'), JSON.stringify(manifest))
    expect(run('plan')).toContain('nothing to apply')
    write(applied(canonical), record(canonical, origHash) + `record_type: ALIAS\nalias_of: other.applied\nexecuted_as: supabase/migrations/${orig}\n`)
    expect(fails('plan')).toContain('invalid or unrecognized alias')
  })
  it('detects altered canonical SQL even when both records carry the expected hash', () => {
    writeFileSync(join(root, 'supabase/migrations', canonical), 'select 42;\n')
    expect(fails('audit-records')).toContain('ALIAS MISSING OR INVALID')
  })
  it('reports exactly the hashes in both records, without writing anything', () => {
    const before = createHash('sha256').update(readFileSync(join(ledger, applied(orig)))).digest('hex')
    run('audit-records')
    expect(createHash('sha256').update(readFileSync(join(ledger, applied(orig)))).digest('hex')).toBe(before)
  })
})
