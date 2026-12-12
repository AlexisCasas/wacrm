import { defineConfig } from 'vitest/config'

// Synthetic QA only (.github/workflows/ord-cancel-ui-qa.yml): needs a disposable local Supabase. Not part of `npm test`.
export default defineConfig({
  root: process.cwd(),
  resolve: { tsconfigPaths: true },
  test: { environment: 'node', include: ['scripts/qa/ord-cancel-ui/*.qa.test.ts'], testTimeout: 60_000, hookTimeout: 120_000 },
})
