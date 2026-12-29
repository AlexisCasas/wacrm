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
  // Final Phase 3 migrations: their own inventory, checksum-bound like the others.
  const phaseThree = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'f3-final-migration-manifest.json'), 'utf8')).migrations || []
  for (const r of phaseThree) {
    const p = path.join(repo, 'supabase', 'migrations', r.file)
    if (!fs.existsSync(p)) problems.push('missing phase 3 migration ' + r.file)
    else if (crypto.createHash('sha256').update(fs.readFileSync(p, 'utf8').replace(/\r\n/g, '\n')).digest('hex') !== r.sha256) {
      problems.push('checksum mismatch ' + r.file)
    }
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
  // BSUID-SEND-01 has its own opt-in deployment gate, not F3 nor the legacy release ledger.
  const bsuidManual = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'bsuid-manual-template-manifest.json'), 'utf8'))
  if (bsuidManual.schema !== 1 || bsuidManual.scope !== 'bsuid-manual-template-only' ||
      bsuidManual.migrations.length !== 1) problems.push('invalid BSUID manual template manifest')
  const bsuidManualVersions = new Set()
  for (const r of bsuidManual.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid BSUID manual template version/name')
    if (bsuidManualVersions.has(r.version)) problems.push('duplicate BSUID manual template version')
    bsuidManualVersions.add(r.version)
    if (!fs.existsSync(p)) problems.push('missing BSUID manual template migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // ROS-09A: additive queue, off without a settings row; its own checksum inventory.
  const ros09a = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'ros09a-deferred-destination-manifest.json'), 'utf8'))
  if (ros09a.schema !== 1 || ros09a.scope !== 'ros09a-deferred-destination-only' || ros09a.migrations.length !== 1) problems.push('invalid ROS-09A manifest')
  for (const r of ros09a.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid ROS-09A migration version/name')
    if (!fs.existsSync(p)) problems.push('missing ROS-09A migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // ROS-02: additive chat document search, off without a settings row; its own checksum inventory.
  const ros02 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'ros02-chat-document-search-manifest.json'), 'utf8'))
  if (ros02.schema !== 1 || ros02.scope !== 'ros02-chat-document-search-only' || ros02.migrations.length !== 1) problems.push('invalid ROS-02 manifest')
  for (const r of ros02.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid ROS-02 migration version/name')
    if (!fs.existsSync(p)) problems.push('missing ROS-02 migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // FIN-FIX-03: administrative closure without voucher; replaces two functions only, own checksum inventory and rollback script.
  const finFix03 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'fin-fix-03-manifest.json'), 'utf8'))
  if (finFix03.schema !== 1 || finFix03.scope !== 'fin-fix-03-close-without-voucher-only' || finFix03.migrations.length !== 1) problems.push('invalid FIN-FIX-03 manifest')
  for (const r of finFix03.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid FIN-FIX-03 migration version/name')
    if (!fs.existsSync(p)) problems.push('missing FIN-FIX-03 migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // FLOW-DUP-01: duplicate a flow atomically; adds ONE function, no table/column change; own checksum inventory and rollback script.
  const flowDup01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-dup-01-manifest.json'), 'utf8'))
  if (flowDup01.schema !== 1 || flowDup01.scope !== 'flow-dup-01-duplicate-flow-only' || flowDup01.migrations.length !== 1) problems.push('invalid FLOW-DUP-01 manifest')
  for (const r of flowDup01.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid FLOW-DUP-01 migration version/name')
    if (!fs.existsSync(p)) problems.push('missing FLOW-DUP-01 migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  const sheetSnapshot = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'order-sheet-snapshot-manifest.json'), 'utf8'))
  if (sheetSnapshot.schema !== 1 || sheetSnapshot.scope !== 'order-sheet-snapshot-only' || sheetSnapshot.migrations.length !== 1) problems.push('invalid ORDER-SHEET-SNAPSHOT manifest')
  for (const r of sheetSnapshot.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  // Campaign sellers: additive, assigns nothing until a campaign has a seller; own checksum inventory and rollback script.
  const campaignSeller = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'campaign-seller-manifest.json'), 'utf8'))
  if (campaignSeller.schema !== 1 || campaignSeller.scope !== 'campaign-seller-only' || campaignSeller.migrations.length !== 1) problems.push('invalid CAMPAIGN-SELLER manifest')
  for (const r of campaignSeller.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid CAMPAIGN-SELLER migration version/name')
    if (!fs.existsSync(p)) problems.push('missing CAMPAIGN-SELLER migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // Shalom packaging notice: additive and off by default; own checksum inventory.
  const packagingNotice = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'shalom-packaging-notice-manifest.json'), 'utf8'))
  if (packagingNotice.schema !== 1 || packagingNotice.scope !== 'shalom-packaging-notice-only' || packagingNotice.migrations.length !== 1) problems.push('invalid PACKAGING-NOTICE manifest')
  for (const r of packagingNotice.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid PACKAGING-NOTICE migration version/name')
    if (!fs.existsSync(p)) problems.push('missing PACKAGING-NOTICE migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // CLOSE-FOLLOWUP-01: offers flow after an administrative closure. Additive and off by default; own checksum inventory.
  const closeFollowup = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'admin-close-followup-manifest.json'), 'utf8'))
  if (closeFollowup.schema !== 1 || closeFollowup.scope !== 'admin-close-followup-only' || closeFollowup.migrations.length !== 1) problems.push('invalid CLOSE-FOLLOWUP manifest')
  for (const r of closeFollowup.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid CLOSE-FOLLOWUP migration version/name')
    if (!fs.existsSync(p)) problems.push('missing CLOSE-FOLLOWUP migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // ORDER-SCHEDULED-MSG-01: scheduled follow-up messages of an order. Additive and off by default; own checksum inventory.
  const scheduledMessages = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'order-scheduled-messages-manifest.json'), 'utf8'))
  if (scheduledMessages.schema !== 1 || scheduledMessages.scope !== 'order-scheduled-messages-only' || scheduledMessages.migrations.length !== 1) problems.push('invalid ORDER-SCHEDULED-MSG manifest')
  for (const r of scheduledMessages.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid ORDER-SCHEDULED-MSG migration version/name')
    if (!fs.existsSync(p)) problems.push('missing ORDER-SCHEDULED-MSG migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // CHAT-SCHEDULED-MSG-01: a scheduled message no longer needs an order. Own checksum inventory.
  const chatScheduled = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'chat-scheduled-messages-manifest.json'), 'utf8'))
  if (chatScheduled.schema !== 1 || chatScheduled.scope !== 'chat-scheduled-messages-only' || chatScheduled.migrations.length !== 1) problems.push('invalid CHAT-SCHEDULED-MSG manifest')
  for (const r of chatScheduled.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid CHAT-SCHEDULED-MSG migration version/name')
    if (!fs.existsSync(p)) problems.push('missing CHAT-SCHEDULED-MSG migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // INBOX-RLS-01: contacts_select checked once per statement. Policy only; own checksum inventory and rollback script.
  const inboxRls = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'inbox-contacts-policy-manifest.json'), 'utf8'))
  if (inboxRls.schema !== 1 || inboxRls.scope !== 'inbox-contacts-policy-only' || inboxRls.migrations.length !== 1) problems.push('invalid INBOX-RLS manifest')
  for (const r of inboxRls.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid INBOX-RLS migration version/name')
    if (!fs.existsSync(p)) problems.push('missing INBOX-RLS migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // WACRM-PERF-03: dashboard message and automation-log policies plus date indexes; own checksum inventory and rollback scripts.
  const dashRls = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'dashboard-rls-manifest.json'), 'utf8'))
  if (dashRls.schema !== 1 || dashRls.scope !== 'dashboard-rls-only' || dashRls.migrations.length !== 2) problems.push('invalid PERF-03 manifest')
  for (const r of dashRls.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid PERF-03 migration version/name')
    if (!fs.existsSync(p)) problems.push('missing PERF-03 migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // Dashboard message aggregates: two read-only SECURITY INVOKER functions; own checksum inventory and rollback script.
  const dashAgg = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'dashboard-message-aggregates-manifest.json'), 'utf8'))
  if (dashAgg.schema !== 1 || dashAgg.scope !== 'dashboard-message-aggregates-only' || dashAgg.migrations.length !== 1) problems.push('invalid dashboard aggregates manifest')
  for (const r of dashAgg.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid dashboard aggregates migration version/name')
    if (!fs.existsSync(p)) problems.push('missing dashboard aggregates migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // Dashboard chart plan: one setting on the two aggregates; own checksum inventory and rollback script.
  const dashPlan = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'dashboard-chart-plan-manifest.json'), 'utf8'))
  if (dashPlan.schema !== 1 || dashPlan.scope !== 'dashboard-chart-plan-only' || dashPlan.migrations.length !== 1) problems.push('invalid dashboard chart plan manifest')
  for (const r of dashPlan.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid dashboard chart plan migration version/name')
    if (!fs.existsSync(p)) problems.push('missing dashboard chart plan migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // Confirmed Orders: named exceptions to the visibility cutoff; one inert table with its own rollback script.
  const listInclusions = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'confirmed-order-list-inclusions-manifest.json'), 'utf8'))
  if (listInclusions.schema !== 1 || listInclusions.scope !== 'confirmed-order-list-inclusions-only' || listInclusions.migrations.length !== 1) problems.push('invalid confirmed-list inclusions manifest')
  for (const r of listInclusions.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid confirmed-list inclusions migration version/name')
    if (!fs.existsSync(p)) problems.push('missing confirmed-list inclusions migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // WACRM-PERF-02: conversation routing set read once per statement; own checksum inventory and rollback script.
  const convSet = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'inbox-conversations-stage-set-manifest.json'), 'utf8'))
  if (convSet.schema !== 1 || convSet.scope !== 'inbox-conversations-stage-set-only' || convSet.migrations.length !== 1) problems.push('invalid PERF-02 manifest')
  for (const r of convSet.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid PERF-02 migration version/name')
    if (!fs.existsSync(p)) problems.push('missing PERF-02 migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // CALL-ROUTE-01: which profile receives an incoming call. Additive; own checksum inventory and rollback script.
  const callRouting = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'call-inbound-routing-manifest.json'), 'utf8'))
  if (callRouting.schema !== 1 || callRouting.scope !== 'call-inbound-routing-only' || callRouting.migrations.length !== 1) problems.push('invalid CALL-ROUTE manifest')
  for (const r of callRouting.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid CALL-ROUTE migration version/name')
    if (!fs.existsSync(p)) problems.push('missing CALL-ROUTE migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  // CHAT-SCHEDULED-MSG-02: scheduled messages to hidden-number contacts. Additive, off by default; own inventory and rollback script.
  const bsuidScheduled = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'bsuid-scheduled-messages-manifest.json'), 'utf8'))
  if (bsuidScheduled.schema !== 1 || bsuidScheduled.scope !== 'bsuid-scheduled-messages-only' || bsuidScheduled.migrations.length !== 1) problems.push('invalid BSUID-SCHEDULED manifest')
  for (const r of bsuidScheduled.migrations) {
    const p = path.join(MIG, r.file || '')
    if (r.version !== versionOf(r.file || '') || !/^\d{14}$/.test(r.version)) problems.push('invalid BSUID-SCHEDULED migration version/name')
    if (!fs.existsSync(p)) problems.push('missing BSUID-SCHEDULED migration ' + r.file)
    else if (sha(p) !== r.sha256) problems.push('checksum differs: ' + r.file)
  }
  const flowLanes01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-lanes-01-manifest.json'), 'utf8'))
  if (flowLanes01.schema !== 1 || flowLanes01.scope !== 'flow-lanes-01-foundation-only' || flowLanes01.migrations.length !== 1) problems.push('invalid FLOW-LANES-01 manifest')
  for (const r of flowLanes01.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (crypto.createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowTurn01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-turn-01-manifest.json'), 'utf8'))
  if (flowTurn01.schema !== 1 || flowTurn01.scope !== 'flow-turn-01-contact-lease-only' || flowTurn01.migrations.length !== 1) problems.push('invalid FLOW-TURN-01 manifest')
  for (const r of flowTurn01.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowLanes02 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-lanes-02-manifest.json'), 'utf8'))
  if (flowLanes02.schema !== 1 || flowLanes02.scope !== 'flow-lanes-02-behaviour-only' || flowLanes02.migrations.length !== 1) problems.push('invalid FLOW-LANES-02 manifest')
  for (const r of flowLanes02.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowQueue01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-queue-01-manifest.json'), 'utf8'))
  if (flowQueue01.schema !== 1 || flowQueue01.scope !== 'flow-queue-01-inbound-queue-only' || flowQueue01.migrations.length !== 1) problems.push('invalid FLOW-QUEUE-01 manifest')
  for (const r of flowQueue01.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowQueue02 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-queue-02-manifest.json'), 'utf8'))
  if (flowQueue02.schema !== 1 || flowQueue02.scope !== 'flow-queue-02-queue-outcome-only' || flowQueue02.migrations.length !== 1) problems.push('invalid flow-queue-02 manifest')
  for (const r of flowQueue02.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowRoles01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-roles-01-manifest.json'), 'utf8'))
  if (flowRoles01.schema !== 1 || flowRoles01.scope !== 'flow-roles-01-followup-roles-only' || flowRoles01.migrations.length !== 1) problems.push('invalid flow-roles-01 manifest')
  for (const r of flowRoles01.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowReminder01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-reminder-01-manifest.json'), 'utf8'))
  if (flowReminder01.schema !== 1 || flowReminder01.scope !== 'flow-reminder-01-reminder-lane-only' || flowReminder01.migrations.length !== 1) problems.push('invalid flow-reminder-01 manifest')
  for (const r of flowReminder01.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowDrain01 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-drain-01-manifest.json'), 'utf8'))
  if (flowDrain01.schema !== 1 || flowDrain01.scope !== 'flow-drain-01-draining-and-review-only' || flowDrain01.migrations.length !== 1) problems.push('invalid flow-drain-01 manifest')
  for (const r of flowDrain01.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const flowReminder02 = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'flow-reminder-02-manifest.json'), 'utf8'))
  if (flowReminder02.schema !== 1 || flowReminder02.scope !== 'flow-reminder-02-after-confirm-only' || flowReminder02.migrations.length !== 1) problems.push('invalid flow-reminder-02 manifest')
  for (const r of flowReminder02.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const pickupAgeTags = JSON.parse(fs.readFileSync(path.join(repo, 'supabase', 'release', 'pickup-age-tags-manifest.json'), 'utf8'))
  if (pickupAgeTags.schema !== 1 || pickupAgeTags.scope !== 'pickup-age-tags-only' || pickupAgeTags.migrations.length !== 1) problems.push('invalid pickup-age-tags manifest')
  for (const r of pickupAgeTags.migrations) {
    const sql = fs.readFileSync(path.join(repo, 'supabase', 'migrations', r.file), 'utf8').replace(/\r\n/g, '\n')
    if (require('node:crypto').createHash('sha256').update(sql).digest('hex') !== r.sha256) problems.push(`checksum mismatch: ${r.file}`)
  }
  const known = new Set([...listInclusions.migrations.map((r) => r.version), ...dashRls.migrations.map((r) => r.version), ...dashPlan.migrations.map((r) => r.version), ...dashAgg.migrations.map((r) => r.version), ...convSet.migrations.map((r) => r.version), ...inboxRls.migrations.map((r) => r.version), ...bsuidScheduled.migrations.map((r) => r.version), ...callRouting.migrations.map((r) => r.version), ...chatScheduled.migrations.map((r) => r.version), ...scheduledMessages.migrations.map((r) => r.version), ...closeFollowup.migrations.map((r) => r.version), ...packagingNotice.migrations.map((r) => r.version), ...campaignSeller.migrations.map((r) => r.version), ...pickupAgeTags.migrations.map((r) => r.version), ...flowReminder02.migrations.map((r) => r.version), ...flowDrain01.migrations.map((r) => r.version), ...flowReminder01.migrations.map((r) => r.version), ...flowRoles01.migrations.map((r) => r.version), ...flowQueue02.migrations.map((r) => r.version), ...flowQueue01.migrations.map((r) => r.version), ...flowLanes02.migrations.map((r) => r.version), ...flowTurn01.migrations.map((r) => r.version), ...flowLanes01.migrations.map((r) => r.version), ...sheetSnapshot.migrations.map((r) => r.version), ...flowDup01.migrations.map((r) => r.version), ...finFix03.migrations.map((r) => r.version), ...ros02.migrations.map((r) => r.version), ...ros09a.migrations.map((r) => r.version), ...bsuidManualVersions, ...phaseThree.map((r) => r.version), ...carrierVersions, ...postVersions, ...m.production_baseline.map((p) => p.version), ...integrated.map((r) => r.version), ...m.release_migrations.map((r) => r.new_version), ...patches.map((r) => r.new_version)])
  const unknownAfterBaseline = files.filter((f) => versionOf(f) > m.historical_main_max && !known.has(versionOf(f)))
  if (unknownAfterBaseline.length) problems.push(`migrations not described by the manifest: ${unknownAfterBaseline.join(', ')}`)
  if (problems.length) fail(`VERIFY FAILED\n - ${problems.join('\n - ')}`, 2)
  console.log(`VERIFY OK: ${m.release_migrations.length} release migrations ${m.release_migrations[0].new_version}..${m.release_migrations.at(-1).new_version}, contiguous, unique, after ${maxExternal}, checksums match`)
}

function parseApplied(dir) {
  const out = new Map()
  for (const f of fs.existsSync(dir) ? fs.readdirSync(dir) : []) {
    if (!f.endsWith('.applied')) continue
    const text = fs.readFileSync(path.join(dir, f), 'utf8')
    out.set(versionOf(f), { file: f, sha256: (/^sha256:\s*([0-9a-f]{64})/m.exec(text) ?? [])[1] ?? null })
  }
  return out
}

function plan(dir) {
  if (!dir) fail('usage: plan <applied-dir>')
  const m = loadManifest()
  const applied = parseApplied(dir)
  const todo = []
  // 1. every release migration: not recorded -> apply; same checksum -> skip; DIFFERENT checksum -> abort
  for (const r of m.release_migrations) {
    const a = applied.get(r.new_version)
    if (!a) todo.push(r)
    else if (a.sha256 !== r.sha256) fail(`ABORT: ${r.new_version} is recorded as applied (${a.file}) with a DIFFERENT sha256 (${a.sha256 ?? 'none'} != ${r.sha256}). Nothing may be applied.`, 2)
  }
  // 2. the production migrations recorded by operators must still match the tree
  for (const b of m.production_baseline.filter((x) => x.recorded_in_applied)) {
    const a = applied.get(b.version)
    if (!a) fail(`ABORT: production prerequisite ${b.version}_${b.name} has no .applied record in ${dir}`, 2)
    if (a.sha256 !== b.sha256) fail(`ABORT: production record ${a.file} has sha256 ${a.sha256} but the tree has ${b.sha256}`, 2)
  }
  // 3. a recorded version that this release also claims under another name = collision
  for (const [v, a] of applied) {
    const claim = m.release_migrations.find((r) => r.new_version === v)
    if (claim && !a.file.includes(claim.new_file.replace(/\.sql$/, ''))) fail(`ABORT: version ${v} is recorded as ${a.file} but this release uses it for ${claim.new_file}`, 2)
  }
  console.log(todo.length === 0 ? 'PLAN: nothing to apply (every release migration is already recorded with the same checksum)' : `PLAN: apply ${todo.length} migration(s), ONE FILE AT A TIME, in this order:`)
  for (const r of todo) console.log(`  ${String(r.order).padStart(2, '0')}  ${r.new_file}  sha256=${r.sha256.slice(0, 12)}…`)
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
else if (cmd === 'record') record(a, b, c)
else if (cmd === 'generate') generate()
else fail('usage: verify | plan <applied-dir> | record <file> <release-sha> [backup] | generate')
