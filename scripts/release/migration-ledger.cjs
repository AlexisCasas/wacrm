/* Release tooling (LOCAL, read-only on production: it never connects to anything). Production has NO supabase_migrations.schema_migrations: its ledger is one
 * `<version>_<name>.applied` file per migration under /opt/backups/wacrm/migrations-applied. This tool knows the 22 PR-02..PR-06 migrations of the integrated release
 * (supabase/release/migration-manifest.json) and prepares / checks that ledger WITHOUT touching it.
 * The Calling RC2 migrations are verified independently as integrated_external;
 * they are NOT part of this historical PR-02..PR-06 apply/record plan.
 *
 *   node scripts/release/migration-ledger.cjs verify                      the files of the working tree == the manifest (names, order, sha256 of the LF content, contiguous block,
 *                                                                          unique versions, strictly after every production / reserved version)
 *   node scripts/release/migration-ledger.cjs plan <applied-dir>          what a deploy would apply, given a COPY of the .applied directory: skip what is already recorded
 *                                                                          with the SAME sha256, ABORT (exit 2) when a version is recorded with a DIFFERENT sha256, fail when a
 *                                                                          prerequisite production migration is not recorded
 *   node scripts/release/migration-ledger.cjs audit-records <applied-dir>  validate duplicate-version records and declared alias evidence (read-only; not a live DB audit)
 *   node scripts/release/migration-ledger.cjs record <file> <release-sha> [backup]   prints the .applied record a deploy should write for ONE migration (stdout only)
 *   node scripts/release/migration-ledger.cjs generate                    regenerates the manifest from the tree (maintainers only; review the diff)
 * One migration per .applied file; checksum = sha256 of the file with LF line endings (what `git show` / `git archive` yield, and what production's own records use). */
const crypto = require('node:crypto')
const fs = require('node:fs')
const path = require('node:path')

const repo = path.resolve(__dirname, '..', '..')
const MIG = path.join(repo, 'supabase', 'migrations')
const MANIFEST = path.join(repo, 'supabase', 'release', 'migration-manifest.json')

const sha = (file) => crypto.createHash('sha256').update(fs.readFileSync(file, 'utf8').replace(/\r\n/g, '\n')).digest('hex')
const versionOf = (f) => f.split('_')[0]
const fail = (msg, code = 1) => { console.error(msg); process.exit(code) }

function loadManifest() {
  return JSON.parse(fs.readFileSync(MANIFEST, 'utf8'))
}

function verify() {
  const m = loadManifest()
  const problems = []
  const files = fs.readdirSync(MIG).filter((f) => f.endsWith('.sql')).sort()
  const versions = files.map(versionOf)
  const dup = versions.filter((v, i) => versions.indexOf(v) !== i)
  if (dup.length) problems.push(`duplicate versions: ${[...new Set(dup)].join(', ')}`)

  const integrated = m.integrated_external || []
  const maxExternal = [...m.production_baseline.map((p) => p.version), ...m.reserved_external.map((r) => r.version), ...integrated.map((r) => r.version)].sort().at(-1)
  let prev = null
  for (const r of m.release_migrations) {
    const p = path.join(MIG, r.new_file)
    if (!fs.existsSync(p)) { problems.push(`missing ${r.new_file}`); continue }
    if (sha(p) !== r.sha256) problems.push(`checksum differs: ${r.new_file}`)
    if (versionOf(r.new_file) !== r.new_version) problems.push(`version/name mismatch: ${r.new_file}`)
    if (r.new_version <= maxExternal) problems.push(`${r.new_file} is not strictly after the highest production/reserved version ${maxExternal}`)
    if (prev !== null && BigInt(r.new_version) !== BigInt(prev) + 1n) problems.push(`block is not contiguous at ${r.new_file}`)
    if (files.indexOf(r.new_file) !== files.indexOf(m.release_migrations[0].new_file) + (r.order - 1)) problems.push(`order differs in the folder at ${r.new_file}`)
    prev = r.new_version
  }
  for (const b of m.production_baseline) {
    const f = files.find((x) => versionOf(x) === b.version)
    if (!f) problems.push(`production migration ${b.version} is not in the tree`)
    else if (b.sha256 && sha(path.join(MIG, f)) !== b.sha256) problems.push(`production migration ${f} differs from the version production applied`)
  }
  // Calling RC2 is present in this source tree but has its OWN deployment
  // gate and immutable SHA256 inventory. Never silently treat it as one
  // of the 22 orders migrations or as applied in production.
  const integratedVersions = new Set()
  for (const r of integrated) {
    const p = path.join(MIG, r.file)
    if (!/^\d{14}$/.test(r.version) || versionOf(r.file) !== r.version) problems.push(`invalid integrated external version/name: ${r.file}`)
    if (integratedVersions.has(r.version)) problems.push(`duplicate integrated external version: ${r.version}`)
    integratedVersions.add(r.version)
    if (!fs.existsSync(p)) problems.push(`missing integrated external migration: ${r.file}`)
    else if (sha(p) !== r.sha256) problems.push(`checksum differs: ${r.file}`)
  }
  if (integrated.length > 0 && integrated.some((r, i) => i > 0 && r.version <= integrated[i - 1].version)) {
    problems.push('integrated external migrations not strictly sorted by version')
  }
  const patches = m.patch_migrations || []
  for (const r of patches) {
    const p = path.join(MIG, r.new_file)
    if (!fs.existsSync(p)) problems.push(`missing patch ${r.new_file}`)
    else if (sha(p) !== r.sha256) problems.push(`checksum differs: ${r.new_file}`)
    if (r.new_version <= m.release_migrations.at(-1).new_version) problems.push(`patch ${r.new_file} is not after the release block`)
  }
  // The Olva / other-carrier feature has its own frozen, reviewed inventory.
  // It is NOT part of the legacy 22 orders migrations or production apply plan.
  const carrierManifestPath = path.join(repo, 'supabase', 'release', 'other-carriers-migration-manifest.json')
  const carriers = JSON.parse(fs.readFileSync(carrierManifestPath, 'utf8'))
  const carrierMigrations = carriers.migrations || []
  if (carriers.schema !== 1 || carriers.scope !== 'other-carriers-manual') {
    problems.push('invalid other-carriers manifest header')
  }
  if (carrierMigrations.length !== 18) problems.push('expected exactly 18 other-carriers migrations')
  const carrierVersions = new Set()
  for (let i = 0; i < carrierMigrations.length; i++) {
    const r = carrierMigrations[i]
    const expectedVersion = (BigInt('20261222000000') + BigInt(i)).toString()
    if (r.version !== expectedVersion || versionOf(r.file || '') !== r.version ||
        !/^202612220000[0-9]{2}_[a-z0-9_]+\.sql$/.test(r.file || '')) {
      problems.push('invalid carrier migration version/order/name at index ' + i)
    }
    if (carrierVersions.has(r.version)) problems.push('duplicate carrier version ' + r.version)
    carrierVersions.add(r.version)
    const p = path.join(MIG, r.file || '')
    if (!fs.existsSync(p)) problems.push('missing carrier migration ' + r.file)
    else if (!/^[a-f0-9]{64}$/.test(r.sha256 || '') || sha(p) !== r.sha256) {
      problems.push('checksum differs: ' + r.file)
    }
  }
  // Any extra file in this namespace remains unregistered even if an
  // unrelated release invents or reuses a different migration version.
  for (const f of files.filter((f) => f.startsWith('20261222'))) {
    if (!carrierMigrations.some((r) => r.file === f)) problems.push('unregistered carrier migration: ' + f)
  }
  // Incremental, post-release carrier migrations (e.g. OLVA-FIX-01): registered
  // separately so the frozen 18 and their hashes stay untouched.
  const postRelease = carriers.post_release_migrations || []
  const postVersions = new Set()
  for (let i = 0; i < postRelease.length; i++) {
    const r = postRelease[i]
    const p = path.join(MIG, r.file || '')
    if (!/^\d{14}$/.test(r.version || '') || versionOf(r.file || '') !== r.version) problems.push('invalid post-release carrier version/name at index ' + i)
    if (r.version <= '20261222000017') problems.push('post-release carrier migration must sort after the frozen 18: ' + r.file)
    if (i > 0 && r.version <= postRelease[i - 1].version) problems.push('post-release carrier migrations not strictly sorted')
    if (postVersions.has(r.version)) problems.push('duplicate post-release version ' + r.version)
    postVersions.add(r.version)
    if (!fs.existsSync(p)) problems.push('missing post-release carrier migration ' + r.file)
    else if (!/^[a-f0-9]{64}$/.test(r.sha256 || '') || sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  const known = new Set([...carrierVersions, ...postVersions, ...m.production_baseline.map((p) => p.version), ...integrated.map((r) => r.version), ...m.release_migrations.map((r) => r.new_version), ...patches.map((r) => r.new_version)])
  const unknownAfterBaseline = files.filter((f) => versionOf(f) > m.historical_main_max && !known.has(versionOf(f)))
  if (unknownAfterBaseline.length) problems.push(`migrations not described by the manifest: ${unknownAfterBaseline.join(', ')}`)
  if (problems.length) fail(`VERIFY FAILED\n - ${problems.join('\n - ')}`, 2)
  console.log(`VERIFY OK: ${m.release_migrations.length} release migrations ${m.release_migrations[0].new_version}..${m.release_migrations.at(-1).new_version}, contiguous, unique, after ${maxExternal}, checksums match`)
}

// Keep every record: production has distinct migrations that share the same 14-digit version.
function parseApplied(dir) {
  if (!fs.existsSync(dir) || !fs.statSync(dir).isDirectory()) fail(`ABORT: ledger directory not found: ${dir}`, 2)
  const byVersion = new Map()
  const byName = new Map()
  for (const f of fs.readdirSync(dir).sort()) {
    if (!f.endsWith('.applied')) continue
    if (!/^\d{14}_[a-z0-9_]+\.applied$/.test(f)) fail(`ABORT: invalid applied filename: ${f}`, 2)
    const full = path.join(dir, f)
    if (!fs.lstatSync(full).isFile()) fail(`ABORT: applied record is not a regular file: ${f}`, 2)
    const text = fs.readFileSync(full, 'utf8')
    const hashes = [...text.matchAll(/^sha256:[ \t]*([0-9a-f]{64})[ \t]*\r?$/gm)].map(m => m[1])
    const record = { file: f, sha256: hashes.length === 1 ? hashes[0] : null, text }
    const version = versionOf(f)
    const records = byVersion.get(version) ?? []
    records.push(record)
    byVersion.set(version, records)
    byName.set(f, record)
  }
  return { byVersion, byName }
}

function field(text, name) {
  const matches = [...text.matchAll(new RegExp(`^${name}:[ \\t]*(.*?)[ \\t]*\\r?$`, 'gm'))]
  return matches.length === 1 ? matches[0][1] : null
}

function validAliasManifestEntry(a) {
  return a.automatic_apply === false && /^\d{14}_[a-z0-9_]+\.sql$/.test(a.canonical_file ?? '') &&
    /^\d{14}_[a-z0-9_]+\.sql$/.test(a.reported_production_file ?? '') &&
    versionOf(a.canonical_file) === a.canonical_version && versionOf(a.reported_production_file) === a.reported_production_version &&
    /^[0-9a-f]{64}$/.test(a.sha256 ?? '') && fs.existsSync(path.join(MIG, a.canonical_file)) && sha(path.join(MIG, a.canonical_file)) === a.sha256
}
function aliasValid(applied, a) {
  if (!validAliasManifestEntry(a)) return false
  const original = a.reported_production_file.replace(/\.sql$/, '.applied')
  const canonical = a.canonical_file.replace(/\.sql$/, '.applied')
  const source = applied.byName.get(original)
  const alias = applied.byName.get(canonical)
  return !!source && !!alias && source.sha256 === a.sha256 && alias.sha256 === a.sha256 &&
    field(source.text, 'migration') === `supabase/migrations/${a.reported_production_file}` &&
    field(alias.text, 'migration') === `supabase/migrations/${a.canonical_file}` && field(alias.text, 'alias_of') === original &&
    field(alias.text, 'executed_as') === `supabase/migrations/${a.reported_production_file}` &&
    /^ALIAS(?:\s|$)/.test(field(alias.text, 'record_type') ?? '') &&
    (applied.byVersion.get(a.canonical_version) ?? []).every(r => r.file === canonical)
}
function loadAliases() {
  const aliases = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'migration-version-aliases.json'), 'utf8'))
  if (aliases.schema !== 1 || !Array.isArray(aliases.aliases) || aliases.aliases.length === 0) fail('ABORT: invalid or empty alias manifest', 2)
  return aliases.aliases
}

function matchApplied(applied, version, sqlFile, expectedHash, required) {
  const expected = sqlFile.replace(/\.sql$/, '.applied')
  const records = applied.byVersion.get(version) ?? []
  const exact = applied.byName.get(expected)
  if (!exact) {
    if (records.length) fail(`ABORT: version ${version} has records ${records.map(r => r.file).join(', ')} but expected ${expected}`, 2)
    if (required) fail(`ABORT: production prerequisite ${expected} has no applied record`, 2)
    return false
  }
  // A second unrecognized name for a planned version is ambiguous even if the expected record exists.
  const extra = records.filter(r => r.file !== expected)
  const aliases = extra.length ? loadAliases() : []
  const unknown = extra.filter(r => !aliases.some(a => a.reported_production_version === version &&
    a.reported_production_file?.replace(/\.sql$/, '.applied') === r.file && aliasValid(applied, a)))
  if (unknown.length) fail(`ABORT: version ${version} has ambiguous additional records: ${unknown.map(r => r.file).join(', ')}`, 2)
  if (exact.sha256 !== expectedHash) fail(`ABORT: ${expected} has missing, malformed, duplicate or DIFFERENT sha256`, 2)
  // An alias is evidence of a previous execution, not an ordinary applied record.
  // Its provenance must be verified even when the version itself is unambiguous.
  if (/^(?:alias_of|record_type):/m.test(exact.text)) {
    const known = loadAliases().find(a => a.canonical_file === sqlFile && a.canonical_version === version)
    if (!known || !aliasValid(applied, known)) fail(`ABORT: invalid or unrecognized alias ${expected}`, 2)
  }
  return true
}

function plan(dir) {
  if (!dir) fail('usage: plan <applied-dir>')
  const m = loadManifest()
  const applied = parseApplied(dir)
  const todo = []
  for (const r of m.release_migrations) {
    if (!matchApplied(applied, r.new_version, r.new_file, r.sha256, false)) todo.push(r)
  }
  for (const b of m.production_baseline.filter(x => x.recorded_in_applied)) {
    matchApplied(applied, b.version, b.file, b.sha256, true)
  }
  console.log(todo.length === 0 ? 'PLAN: nothing to apply (every release migration is already recorded with the same checksum)' : `PLAN: apply ${todo.length} migration(s), ONE FILE AT A TIME, in this order:`)
  for (const r of todo) console.log(`  ${String(r.order).padStart(2, '0')}  ${r.new_file}  sha256=${r.sha256.slice(0, 12)}…`)
  console.log('SCOPE: historical release migrations only; patch migrations, carrier migrations and aliases are NOT planned. Run audit-records separately.')
}

// Read-only evidence audit. This does not verify live DB objects or authorize an apply.
function auditRecords(dir) {
  if (!dir) fail('usage: audit-records <applied-dir>')
  const records = parseApplied(dir)
  const aliases = loadAliases()
  let failed = false
  const carriers = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'other-carriers-migration-manifest.json'), 'utf8'))
  const registered = [...(carriers.migrations ?? []), ...(carriers.post_release_migrations ?? [])]
  for (const [version, group] of records.byVersion) {
    if (group.length <= 1) continue
    console.log(`SHARED VERSION ${version}: ${group.map(r => r.file).join(', ')}`)
    const valid = group.every(r => {
      const normal = registered.find(m => m.version === version && m.file?.replace(/\.sql$/, '.applied') === r.file)
      if (normal) return r.sha256 === normal.sha256 && field(r.text, 'migration') === `supabase/migrations/${normal.file}`
      return aliases.some(a => a.reported_production_version === version && a.reported_production_file?.replace(/\.sql$/, '.applied') === r.file && aliasValid(records, a))
    })
    if (!valid) { console.error(`SHARED VERSION INVALID OR UNRECOGNIZED: ${version}`); failed = true }
  }
  for (const a of aliases) {
    const canonical = a.canonical_file?.replace(/\.sql$/, '.applied') ?? 'unknown'
    const original = a.reported_production_file?.replace(/\.sql$/, '.applied') ?? 'unknown'
    if (!aliasValid(records, a)) {
      console.error(`ALIAS MISSING OR INVALID: ${canonical} -> ${original}; do not apply automatically`)
      failed = true
      continue
    }
    console.log(`ALIAS VERIFIED: ${canonical} -> ${original} sha256=${a.sha256}`)
  }
  if (failed) fail('AUDIT FAILED: reconcile evidence manually; no SQL or records were changed', 2)
  console.log(`AUDIT OK: ${records.byName.size} records across ${records.byVersion.size} versions; live database was not inspected`)
}

function record(file, release, backup) {
  if (!file || !release) fail('usage: record <migration-file> <release-sha> [backup-dir]')
  const m = loadManifest()
  const r = m.release_migrations.find((x) => x.new_file === path.basename(file))
  if (!r) fail(`${file} is not a release migration`)
  const body = [
    `migration: supabase/migrations/${r.new_file}`,
    `commit: ${release}`,
    `sha256: ${r.sha256}`,
    `applied_at_utc: <fill in at apply time: start..end>`,
    `applied_by: <operator session> (psql -1, ON_ERROR_STOP, lock_timeout=3s, statement_timeout=30s)`,
    `backup: ${backup ?? '<verified predeploy backup directory>'}`,
    `result: <psql command tags> (rc=<n>)`,
    `original_release_version: ${r.old_version} (${r.old_file})`,
    `note: production has no schema_migrations table; this file is the record. One migration per record; never bulk-apply.`,
  ].join('\n')
  console.log(body)
}

function generate() {
  // Maintainers only: rebuilds the checksums of the release block from the current tree, keeping the OLD -> NEW map already in the manifest.
  const m = loadManifest()
  for (const r of m.release_migrations) r.sha256 = sha(path.join(MIG, r.new_file))
  for (const r of m.integrated_external || []) r.sha256 = sha(path.join(MIG, r.file))
  for (const b of m.production_baseline) {
    const f = fs.readdirSync(MIG).find((x) => versionOf(x) === b.version)
    if (f) b.sha256 = sha(path.join(MIG, f))
  }
  fs.writeFileSync(MANIFEST, `${JSON.stringify(m, null, 2)}\n`)
  console.log('manifest checksums regenerated; review the diff')
}

const [cmd, a, b, c] = process.argv.slice(2)
if (cmd === 'verify') verify()
else if (cmd === 'plan') plan(a)
else if (cmd === 'audit-records') auditRecords(a)
else if (cmd === 'record') record(a, b, c)
else if (cmd === 'generate') generate()
else fail('usage: verify | plan <applied-dir> | audit-records <applied-dir> | record <file> <release-sha> [backup] | generate')
