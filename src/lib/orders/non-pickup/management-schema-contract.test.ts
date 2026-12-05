import { readFileSync, readdirSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// Prevent accidental promotion of this *design* into an executable migration.
// These tests prove only structural invariants, not SQL execution or RLS.
const staged = 'supabase/staged/non_pickup_case_management_DRAFT.sql'
const sql = readFileSync(staged, 'utf8').replace(/--[^\n]*/g, '')
const migrations = readdirSync('supabase/migrations')

describe('F3-NR-02: staged management ledger, never a production migration', () => {
  it('exists outside the executable migration directory', () => {
    expect(staged).not.toContain('/migrations/')
    expect(migrations.some(x => x.includes('non_pickup_case_management'))).toBe(false)
  })

  it('adds independent state, append-only events and an idempotency ledger', () => {
    for (const table of ['non_pickup_case_settings', 'non_pickup_cases', 'non_pickup_case_events', 'non_pickup_case_requests']) {
      expect(sql).toContain(`CREATE TABLE public.${table}`)
      expect(sql).toContain(`ALTER TABLE public.${table} ENABLE ROW LEVEL SECURITY`)
    }
    expect(sql).toContain('UNIQUE (case_id, version)')
    expect(sql).toContain('PRIMARY KEY(account_id, request_key)')
    expect(sql).toContain('UNIQUE (account_id, order_id, identifier_version, destination_episode)')
    expect(sql).toContain('WHERE management_status <> \'resolved\'')
    expect(sql).toContain('enabled BOOLEAN NOT NULL DEFAULT FALSE')
  })

  it('requires evidence to confirm physical return and leaves no implicit payment or resale action', () => {
    expect(sql).toContain("action = 'confirm_return'")
    expect(sql).toContain('physical_receipt_id IS NOT NULL')
    expect(sql).toContain('row_version INTEGER NOT NULL DEFAULT 1')
    expect(sql).toContain('payload_hash TEXT NOT NULL')
    expect(sql).not.toMatch(/\b(CREATE TRIGGER|GRANT EXECUTE|INSERT INTO|DELETE FROM|UPDATE public\.)\b/i)
  })

  it('cannot change any pre-existing operational table or grant browser access', () => {
    expect(sql).not.toMatch(/ALTER TABLE public\.(order_|shalom_|logistics_)/i)
    expect(sql).not.toMatch(/CREATE (OR REPLACE )?FUNCTION/i)
    expect(sql).not.toMatch(/\bGRANT\b/i)
    expect(sql).toContain('FROM PUBLIC, anon, authenticated')
  })
})
