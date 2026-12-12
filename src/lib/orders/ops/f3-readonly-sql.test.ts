import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { describe, expect, it } from 'vitest'

// Contract of the Phase 3 production measurements (supabase/ops/f3-readonly-measurements.sql): it must stay a READ-ONLY script. The file is not run here
// (CI runs it on a disposable database); this only reads its text, so a later edit cannot slip a write into it.
const root = process.cwd()
const raw = readFileSync(join(root, 'supabase/ops/f3-readonly-measurements.sql'), 'utf8')
const code = raw
  .split('\n')
  .filter((line) => !line.trim().startsWith('--') && !line.trim().startsWith('\\'))
  .map((line) => line.replace(/--.*$/, ''))
  .join('\n')
  .replace(/'(?:[^']|'')*'/g, "''")

describe('f3-readonly-measurements.sql', () => {
  it('is one READ ONLY transaction that ends in ROLLBACK', () => {
    expect(code.trim().startsWith('BEGIN READ ONLY;')).toBe(true)
    expect(code.trim().endsWith('ROLLBACK;')).toBe(true)
    expect(code.match(/\bBEGIN\b/gi)).toHaveLength(1)
    expect(code.match(/\bCOMMIT\b/gi)).toBeNull()
  })

  it('has its own timeouts', () => {
    for (const setting of ['statement_timeout', 'lock_timeout', 'idle_in_transaction_session_timeout']) {
      expect(code).toMatch(new RegExp(`SET LOCAL ${setting}`))
    }
  })

  it.each([
    'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'DROP', 'CREATE', 'ALTER', 'GRANT', 'REVOKE', 'COPY', 'VACUUM', 'REINDEX', 'CLUSTER', 'LOCK',
    'COMMENT', 'DO', 'CALL', 'EXECUTE', 'PERFORM', 'NOTIFY', 'LISTEN', 'REFRESH', 'MERGE', 'pg_sleep', 'pg_terminate_backend', 'pg_cancel_backend',
    'set_config', 'nextval', 'setval',
  ])('never uses %s', (word) => {
    expect(code).not.toMatch(new RegExp(`\\b${word}\\b`, 'i'))
  })

  it('never runs ANALYZE as a statement, and only EXPLAINs without ANALYZE', () => {
    expect(code).not.toMatch(/^\s*ANALYZE\b/im)
    for (const m of code.matchAll(/\bEXPLAIN\s*\(([^)]*)\)/gi)) expect(m[1]).toMatch(/ANALYZE\s+OFF/i)
    expect(code).not.toMatch(/\bEXPLAIN\s+ANALYZE\b/i)
  })

  it('never reads a query text, a message or a customer field', () => {
    expect(code).not.toMatch(/\bquery\b\s*(,|FROM)/i)
    expect(code).not.toMatch(/\b(content_text|customer_name|phone|email|storage_path|original_filename)\b/i)
  })
})
