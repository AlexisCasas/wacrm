import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'

// Structural guards, not database behaviour tests: SQL migration and actual
// RLS/authorisation still require disposable Postgres integration checks.
const sql = readFileSync('supabase/staged/20261223000000_non_pickup_age_read.sql', 'utf8')
const executable = sql.replace(/--[^\n]*/g, '')

describe('F3-NR-04: read-only age-window query joined with the staged management ledger', () => {
  it('uses the established Shalom evaluator and authoritative Lima calendar day', () => {
    expect(executable).toContain("public.shalom_no_pickup_evaluate(p_account, 16, now())")
    expect(executable).toContain("AT TIME ZONE 'America/Lima'")
    expect(executable).toContain(">= 20")
    expect(executable).toContain(">= 30")
  })

  it('filters in Postgres before the keyset LIMIT, not a client-side truncated page', () => {
    expect(executable).toContain("q.order_id < p_after")
    expect(executable).toContain("ORDER BY q.order_id DESC")
    expect(executable).toContain("p_limit BETWEEN 1 AND 50")
    expect(executable).toContain("LIMIT LEAST(GREATEST(p_limit, 1), 50) + 1")
  })

  it('keeps shipment, finances, messages and incidents unchanged', () => {
    expect(executable).not.toMatch(/\b(INSERT INTO|UPDATE public\.|DELETE FROM|TRUNCATE|cron\.schedule|pg_net|http_post)\b/i)
    expect(executable).not.toMatch(/CREATE (OR REPLACE )?FUNCTION public\.(apply_shipment_poll|evaluate_pickup_abandonment)/i)
  })

  it('never grants the privileged evaluator wrapper to browser roles', () => {
    expect(executable).toMatch(/REVOKE ALL ON FUNCTION public\.list_non_pickup_age_candidates\([\s\S]*?FROM PUBLIC, anon, authenticated;/)
    expect(executable).toMatch(/GRANT EXECUTE ON FUNCTION public\.list_non_pickup_age_candidates\([\s\S]*?TO service_role;/)
    expect(executable).toContain('s.logistics_mvp_enabled IS TRUE')
    expect(executable).toContain('s.shalom_tracking_enabled IS TRUE')
  })

  it('shows solved cases only in history and keeps other management states active', () => {
    expect(executable).toContain("p_filter IN ('active', 'review_offer', 'abandonment_review', 'requires_review', 'resolved')")
    expect(executable).toContain("p_filter = 'resolved' AND q.management_status = 'resolved'")
    expect(executable).toContain("q.management_status IS DISTINCT FROM 'resolved'")
    expect(executable).toContain('LEFT JOIN public.non_pickup_cases c')
    expect(executable).toContain('c.identifier_version = e.identifier_version')
    expect(executable).toContain('c.destination_episode = e.destination_episode')
    expect(executable).toContain('c.arrival_date = e.arrival_date')
  })
})
