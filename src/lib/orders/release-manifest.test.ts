import { execFileSync } from 'node:child_process'
import { createHash } from 'node:crypto'
import { readFileSync, readdirSync } from 'node:fs'
import { resolve } from 'node:path'

import { describe, expect, it } from 'vitest'

// Integration release (production source + PR-02..PR-06): the 22 PR migrations live in ONE new contiguous block AFTER every migration production applied and every
// version another branch reserves, with the same relative order; the production migrations stay exactly what production ran. supabase/release/migration-manifest.json is
// the OLD -> NEW record; scripts/release/migration-ledger.cjs is the (local, read-only) checker the future deploy uses.

const root = process.cwd()
const manifest = JSON.parse(readFileSync(resolve(root, 'supabase/release/migration-manifest.json'), 'utf8')) as {
  production_baseline: Array<{ version: string; file: string; sha256: string; recorded_in_applied: boolean }>
  reserved_external: Array<{ version: string }>
  integrated_external: Array<{ version: string; file: string; sha256: string; execution_policy: string }>
  release_migrations: Array<{ order: number; old_version: string; old_file: string; new_version: string; new_file: string; sha256: string }>
}
const files = readdirSync(resolve(root, 'supabase/migrations')).filter((f) => f.endsWith('.sql')).sort()
const version = (f: string) => f.split('_')[0]
const bsuidManual = JSON.parse(readFileSync(resolve(root, 'supabase/release/bsuid-manual-template-manifest.json'), 'utf8')) as {
  schema: number; scope: string; migrations: Array<{ version: string; file: string; sha256: string }>
}
const ros09a = JSON.parse(readFileSync(resolve(root, 'supabase/release/ros09a-deferred-destination-manifest.json'), 'utf8')) as typeof bsuidManual
const ros02 = JSON.parse(readFileSync(resolve(root, 'supabase/release/ros02-chat-document-search-manifest.json'), 'utf8')) as typeof bsuidManual
const finFix03 = JSON.parse(readFileSync(resolve(root, 'supabase/release/fin-fix-03-manifest.json'), 'utf8')) as typeof bsuidManual
const flowDup01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-dup-01-manifest.json'), 'utf8')) as typeof bsuidManual
const orderSheetSnapshot = JSON.parse(readFileSync(resolve(root, 'supabase/release/order-sheet-snapshot-manifest.json'), 'utf8')) as typeof bsuidManual
const flowLanes01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-lanes-01-manifest.json'), 'utf8')) as typeof bsuidManual
const flowTurn01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-turn-01-manifest.json'), 'utf8')) as typeof bsuidManual
const flowLanes02 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-lanes-02-manifest.json'), 'utf8')) as typeof bsuidManual
const flowQueue01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-queue-01-manifest.json'), 'utf8')) as typeof bsuidManual
const flowQueue02 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-queue-02-manifest.json'), 'utf8')) as typeof bsuidManual
const flowRoles01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-roles-01-manifest.json'), 'utf8')) as typeof bsuidManual
const flowReminder01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-reminder-01-manifest.json'), 'utf8')) as typeof bsuidManual
const flowDrain01 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-drain-01-manifest.json'), 'utf8')) as typeof bsuidManual
const flowReminder02 = JSON.parse(readFileSync(resolve(root, 'supabase/release/flow-reminder-02-manifest.json'), 'utf8')) as typeof bsuidManual
const pickupAgeTags = JSON.parse(readFileSync(resolve(root, 'supabase/release/pickup-age-tags-manifest.json'), 'utf8')) as typeof bsuidManual
const campaignSeller = JSON.parse(readFileSync(resolve(root, 'supabase/release/campaign-seller-manifest.json'), 'utf8')) as typeof bsuidManual
const packagingNotice = JSON.parse(readFileSync(resolve(root, 'supabase/release/shalom-packaging-notice-manifest.json'), 'utf8')) as typeof bsuidManual
const closeFollowup = JSON.parse(readFileSync(resolve(root, 'supabase/release/admin-close-followup-manifest.json'), 'utf8')) as typeof bsuidManual
const scheduledMessages = JSON.parse(readFileSync(resolve(root, 'supabase/release/order-scheduled-messages-manifest.json'), 'utf8')) as typeof bsuidManual
const chatScheduled = JSON.parse(readFileSync(resolve(root, 'supabase/release/chat-scheduled-messages-manifest.json'), 'utf8')) as typeof bsuidManual
const callRouting = JSON.parse(readFileSync(resolve(root, 'supabase/release/call-inbound-routing-manifest.json'), 'utf8')) as typeof bsuidManual
const inboxRls = JSON.parse(readFileSync(resolve(root, 'supabase/release/inbox-contacts-policy-manifest.json'), 'utf8')) as typeof bsuidManual
const convSet = JSON.parse(readFileSync(resolve(root, 'supabase/release/inbox-conversations-stage-set-manifest.json'), 'utf8')) as typeof bsuidManual
const dashRls = JSON.parse(readFileSync(resolve(root, 'supabase/release/dashboard-rls-manifest.json'), 'utf8')) as typeof bsuidManual
const dashAgg = JSON.parse(readFileSync(resolve(root, 'supabase/release/dashboard-message-aggregates-manifest.json'), 'utf8')) as typeof bsuidManual
const dashPlan = JSON.parse(readFileSync(resolve(root, 'supabase/release/dashboard-chart-plan-manifest.json'), 'utf8')) as typeof bsuidManual
const listInclusions = JSON.parse(readFileSync(resolve(root, 'supabase/release/confirmed-order-list-inclusions-manifest.json'), 'utf8')) as typeof bsuidManual
const bsuidScheduled = JSON.parse(readFileSync(resolve(root, 'supabase/release/bsuid-scheduled-messages-manifest.json'), 'utf8')) as typeof bsuidManual
const phaseThree = JSON.parse(readFileSync(resolve(root, 'supabase/release/f3-final-migration-manifest.json'), 'utf8')) as {
  migrations: Array<{ version: string; file: string; sha256: string }>
}

describe('release migration block', () => {
  it('the checker agrees (names, order, contiguity, uniqueness, checksums)', () => {
    const out = execFileSync(process.execPath, ['scripts/release/migration-ledger.cjs', 'verify'], { cwd: root }).toString()
    expect(out).toMatch(/VERIFY OK: 22 release migrations 20261204000000\.\.20261204000021/)
  })

  it('tracks all 8 Calling RC2 migrations separately with exact source checksums', () => {
    const external = manifest.integrated_external
    const expectedFiles = [
      '20261129000000_whatsapp_calling_sessions_permissions.sql',
      '20261130000000_whatsapp_calling_agent_attribution.sql',
      '20261130000001_whatsapp_calling_signaling.sql',
      '20261130000002_whatsapp_call_claim_no_reclaim_after_accept.sql',
      '20261130000003_whatsapp_calling_inbound_association_lifecycle.sql',
      '20261130000004_whatsapp_calling_authoritative_timing.sql',
      '20261201000000_whatsapp_call_terminal_reservation.sql',
      '20261201000001_whatsapp_call_signal_fencing.sql',
    ]
    expect(external.map((m) => m.file)).toEqual(expectedFiles)
    expect(external.map((m) => m.version)).toEqual([...external.map((m) => m.version)].sort())
    for (const m of external) {
      expect(m.version).toBe(version(m.file))
      expect(m.execution_policy).toMatch(/separate verified migration gate/)
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
    // Orders migration-ledger plan manages ONLY its original 22 migrations.
    for (const m of external) {
      expect(manifest.release_migrations.some((r) => r.new_version === m.version)).toBe(false)
    }
  })

  it('every migration version is unique (the CI rule "no duplicated versions")', () => {
    const versions = files.map(version)
    expect(versions.filter((v, i) => versions.indexOf(v) !== i)).toEqual([])
  })

  it('the 22 keep their original relative order and sort after EVERY production / reserved version', () => {
    const olds = manifest.release_migrations.map((m) => m.old_version)
    expect([...olds].sort()).toEqual(olds)
    const news = manifest.release_migrations.map((m) => m.new_version)
    expect(news).toHaveLength(22)
    const maxExternal = [...manifest.production_baseline.map((p) => p.version), ...manifest.reserved_external.map((r) => r.version), ...manifest.integrated_external.map((r) => r.version)].sort().at(-1)!
    for (const v of news) expect(v > maxExternal).toBe(true)
    // nothing in between; the only files after the block are the declared post-release patches
    const patches = ((manifest as { patch_migrations?: { new_file: string }[] }).patch_migrations ?? []).map((p) => p.new_file)
    const carrier = JSON.parse(readFileSync(resolve(root, 'supabase/release/other-carriers-migration-manifest.json'), 'utf8')) as {
      migrations: Array<{ version: string; file: string; sha256: string }>
      post_release_migrations?: Array<{ version: string; file: string; sha256: string }>
    }
    expect(files.slice(files.indexOf(manifest.release_migrations[0].new_file)))
      .toEqual([...manifest.release_migrations.map((m) => m.new_file), ...patches, ...carrier.migrations.map((m) => m.file), ...(carrier.post_release_migrations ?? []).map((m) => m.file), ...phaseThree.migrations.map((m) => m.file), ...bsuidManual.migrations.map((m) => m.file), ...ros09a.migrations.map((m) => m.file), ...ros02.migrations.map((m) => m.file), ...finFix03.migrations.map((m) => m.file), ...flowDup01.migrations.map((m) => m.file), ...orderSheetSnapshot.migrations.map((m) => m.file), ...flowLanes01.migrations.map((m) => m.file), ...flowTurn01.migrations.map((m) => m.file), ...flowLanes02.migrations.map((m) => m.file), ...flowQueue01.migrations.map((m) => m.file), ...flowQueue02.migrations.map((m) => m.file), ...flowRoles01.migrations.map((m) => m.file), ...flowReminder01.migrations.map((m) => m.file), ...flowDrain01.migrations.map((m) => m.file), ...flowReminder02.migrations.map((m) => m.file), ...pickupAgeTags.migrations.map((m) => m.file), ...campaignSeller.migrations.map((m) => m.file), ...packagingNotice.migrations.map((m) => m.file), ...closeFollowup.migrations.map((m) => m.file), ...scheduledMessages.migrations.map((m) => m.file), ...chatScheduled.migrations.map((m) => m.file), ...callRouting.migrations.map((m) => m.file), ...bsuidScheduled.migrations.map((m) => m.file), ...inboxRls.migrations.map((m) => m.file), ...convSet.migrations.map((m) => m.file), ...dashRls.migrations.map((m) => m.file), ...dashAgg.migrations.map((m) => m.file), ...dashPlan.migrations.map((m) => m.file), ...listInclusions.migrations.map((m) => m.file)].sort())
  })

  it('registers the FLOW-LANES-01 foundation migration independently with immutable checksum', () => {
    expect(flowLanes01.migrations.map((m) => m.file)).toEqual(['20270209000000_flow_run_lanes_foundation.sql'])
    for (const m of flowLanes01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the FLOW-TURN-01 migration independently with immutable checksum', () => {
    expect(flowTurn01.migrations.map((m) => m.file)).toEqual(['20270211000000_flow_contact_turns.sql'])
    for (const m of flowTurn01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the FLOW-QUEUE-01 migration independently with immutable checksum', () => {
    expect(flowQueue01.migrations.map((m) => m.file)).toEqual(['20270213000000_flow_inbound_queue.sql'])
    for (const m of flowQueue01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the flow-queue-02 migration independently with immutable checksum', () => {
    expect(flowQueue02.migrations.map((m) => m.file)).toEqual(['20270214000000_flow_inbound_queue_outcome.sql'])
    for (const m of flowQueue02.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the flow-roles-01 migration independently with immutable checksum', () => {
    expect(flowRoles01.migrations.map((m) => m.file)).toEqual(['20270215000000_flow_followup_roles.sql'])
    for (const m of flowRoles01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the flow-reminder-01 migration independently with immutable checksum', () => {
    expect(flowReminder01.migrations.map((m) => m.file)).toEqual(['20270216000000_flow_reminder_lane.sql'])
    for (const m of flowReminder01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the flow-drain-01 migration independently with immutable checksum', () => {
    expect(flowDrain01.migrations.map((m) => m.file)).toEqual(['20270217000000_flow_lanes_draining_and_review.sql'])
    for (const m of flowDrain01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the scheduled-messages migration independently with immutable checksum', () => {
    expect(scheduledMessages.migrations.map((m) => m.file)).toEqual(['20270223000000_order_scheduled_messages.sql'])
    for (const m of scheduledMessages.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('tracks the hidden-number scheduled message migration by checksum', () => {
    expect(bsuidScheduled.migrations.map((m) => m.file)).toEqual(['20270226000000_bsuid_scheduled_messages.sql'])
    for (const m of bsuidScheduled.migrations) {
      expect(m.version).toBe(version(m.file))
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the inbox contacts policy migration independently with immutable checksum', () => {
    expect(inboxRls.migrations.map((m) => m.file)).toEqual(['20270227000000_inbox_contacts_policy_initplan.sql'])
    for (const m of inboxRls.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the inbox conversations stage-set migration independently with immutable checksum', () => {
    expect(convSet.migrations.map((m) => m.file)).toEqual(['20270228000000_inbox_conversations_stage_set.sql'])
    for (const m of convSet.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the dashboard policy and index migrations independently with immutable checksums', () => {
    expect(dashRls.migrations.map((m) => m.file)).toEqual(['20270228000001_dashboard_rls_set_based.sql', '20270228000002_dashboard_date_indexes.sql'])
    for (const m of dashRls.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the dashboard message aggregates migration independently with immutable checksum', () => {
    expect(dashAgg.migrations.map((m) => m.file)).toEqual(['20270301000000_dashboard_message_aggregates.sql'])
    for (const m of dashAgg.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the dashboard chart plan migration independently with immutable checksum', () => {
    expect(dashPlan.migrations.map((m) => m.file)).toEqual(['20270302000000_dashboard_chart_plan.sql'])
    for (const m of dashPlan.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the confirmed-list inclusions migration independently with immutable checksum', () => {
    expect(listInclusions.migrations.map((m) => m.file)).toEqual(['20270303000000_confirmed_order_list_inclusions.sql'])
    for (const m of listInclusions.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the incoming-call routing migration independently with immutable checksum', () => {
    expect(callRouting.migrations.map((m) => m.file)).toEqual(['20270225000000_whatsapp_call_inbound_routing.sql'])
    for (const m of callRouting.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the chat scheduled-messages migration independently with immutable checksum', () => {
    expect(chatScheduled.migrations.map((m) => m.file)).toEqual(['20270224000000_chat_scheduled_messages.sql'])
    for (const m of chatScheduled.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the admin-close follow-up migration independently with immutable checksum', () => {
    expect(closeFollowup.migrations.map((m) => m.file)).toEqual(['20270222000000_admin_close_followup.sql'])
    for (const m of closeFollowup.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the packaging-notice migration independently with immutable checksum', () => {
    expect(packagingNotice.migrations.map((m) => m.file)).toEqual(['20270221000000_shalom_packaging_notice.sql'])
    for (const m of packagingNotice.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the campaign-seller migration independently with immutable checksum', () => {
    expect(campaignSeller.migrations.map((m) => m.file)).toEqual(['20270220000000_campaign_seller_assignment.sql'])
    for (const m of campaignSeller.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the pickup-age-tags migration independently with immutable checksum', () => {
    expect(pickupAgeTags.migrations.map((m) => m.file)).toEqual(['20270219000000_pickup_age_tags.sql'])
    for (const m of pickupAgeTags.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the flow-reminder-02 migration independently with immutable checksum', () => {
    expect(flowReminder02.migrations.map((m) => m.file)).toEqual(['20270218000000_flow_reminder_after_confirm.sql'])
    for (const m of flowReminder02.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the FLOW-LANES-02 migration independently with immutable checksum', () => {
    expect(flowLanes02.migrations.map((m) => m.file)).toEqual(['20270212000000_flow_followup_behaviour.sql'])
    for (const m of flowLanes02.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the sales-snapshot migration independently with immutable checksum', () => {
    expect(orderSheetSnapshot.migrations.map((m) => m.file)).toEqual(['20270208000000_order_sheet_snapshots.sql'])
    for (const m of orderSheetSnapshot.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers BSUID manual templates independently with immutable checksum', () => {
    expect(bsuidManual.schema).toBe(1)
    expect(bsuidManual.scope).toBe('bsuid-manual-template-only')
    expect(bsuidManual.migrations.map(m => m.file)).toEqual(['20270203000000_bsuid_manual_templates.sql'])
    for (const m of bsuidManual.migrations) {
      expect(version(m.file)).toBe(m.version)
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\\r\\n/g, '\\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the ROS-09A migration independently with immutable checksum', () => {
    expect(ros09a.migrations.map((m) => m.file)).toEqual(['20270204000000_flow_deferred_destination.sql'])
    for (const m of ros09a.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the ROS-02 migration independently with immutable checksum', () => {
    expect(ros02.migrations.map((m) => m.file)).toEqual(['20270205000000_chat_document_search.sql'])
    for (const m of ros02.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the FIN-FIX-03 migration independently with immutable checksum', () => {
    expect(finFix03.migrations.map((m) => m.file)).toEqual(['20270206000000_admin_close_without_voucher.sql'])
    for (const m of finFix03.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the FLOW-DUP-01 migration independently with immutable checksum', () => {
    expect(flowDup01.migrations.map((m) => m.file)).toEqual(['20270207000000_flow_duplicate_atomic.sql'])
    for (const m of flowDup01.migrations) {
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers the final Phase 3 migrations with immutable checksums', () => {
    for (const m of phaseThree.migrations) {
      expect(version(m.file)).toBe(m.version)
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex'), m.file).toBe(m.sha256)
    }
  })

  it('registers the 18 Olva migrations separately with immutable checksums', () => {
    const carrier = JSON.parse(readFileSync(resolve(root, 'supabase/release/other-carriers-migration-manifest.json'), 'utf8')) as {
      schema: number; scope: string; migrations: Array<{ version: string; file: string; sha256: string }>
    }
    expect(carrier.schema).toBe(1)
    expect(carrier.scope).toBe('other-carriers-manual')
    expect(carrier.migrations).toHaveLength(18)
    for (const [i, m] of carrier.migrations.entries()) {
      expect(m.version).toBe((BigInt('20261222000000') + BigInt(i)).toString())
      expect(version(m.file)).toBe(m.version)
      expect(files).toContain(m.file)
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('registers post-release carrier migrations separately, after the frozen 18, with checksums', () => {
    const carrier = JSON.parse(readFileSync(resolve(root, 'supabase/release/other-carriers-migration-manifest.json'), 'utf8')) as {
      migrations: Array<{ version: string }>
      post_release_migrations: Array<{ version: string; file: string; sha256: string }>
    }
    expect(carrier.post_release_migrations.map((m) => m.file)).toEqual([
      '20261223000003_manual_packaging_evidence.sql',
      '20261224000000_manual_receipt_withdrawal.sql',
      '20261224000001_manual_packaging_restart.sql',
      '20261226000000_quick_reply_payment_marker.sql',
      '20261226000001_payment_pending_owner_admin_visibility.sql',
      '20261227000000_shalom_voucher_direct_ready.sql',
      '20261228000000_manual_receipt_supervisor_resolution.sql',
      '20261229000000_order_admin_closure.sql',
      '20261229000001_customer_template_isolation.sql',
      '20261230000000_customer_template_voucher_direct_grants.sql',
      '20261230000001_customer_template_reconcile.sql',
      '20261231000000_manual_packaging_confirm_without_whatsapp.sql',
      '20261231000001_shalom_voucher_direct_hardening.sql',
      '20261231000002_olva_receipt_meta_delivery_guard.sql',
    ])
    for (const m of carrier.post_release_migrations) {
      expect(m.version).toBe(version(m.file))
      expect(carrier.migrations.some((c) => c.version === m.version)).toBe(false)
      expect(m.version > carrier.migrations.at(-1)!.version).toBe(true)
      const sql = readFileSync(resolve(root, 'supabase/migrations', m.file), 'utf8').replace(/\r\n/g, '\n')
      expect(createHash('sha256').update(sql).digest('hex')).toBe(m.sha256)
    }
  })

  it('the production migrations (applied by hand, recorded in .applied) are in the tree and unchanged', () => {
    for (const p of manifest.production_baseline) expect(files, p.file).toContain(p.file)
    const recorded = manifest.production_baseline.filter((p) => p.recorded_in_applied)
    expect(recorded.map((p) => p.version)).toEqual(['20261126000000', '20261127000000'])
    // the sha256 production recorded in its own .applied files (read-only audit, 2026-11-19)
    const sha = Object.fromEntries(recorded.map((p) => [p.version, p.sha256]))
    expect(sha['20261126000000']).toBe('fa2ed3a147ddbd47ebe1c7b51723c028f0e651f9d119100f6990b75635aac8ae')
    expect(sha['20261127000000']).toBe('c90573bcb86fa9091a1d612ed339b23a1e3891fac4abf7436103168a131d6cdd')
  })

  it('the PR-03 routing migration keeps the exact content PR-03 froze (the rename changed nothing inside the SQL)', () => {
    const m = manifest.release_migrations.find((r) => r.old_file === '20261128000000_conversation_routing.sql')!
    expect(m.new_file).toBe('20261204000002_conversation_routing.sql')
    expect(m.sha256).toBe('931ad2b6597b8995c89c2d435fc7b35f12bbdccb6d4643571dad58fe43ffa298')
  })
})
