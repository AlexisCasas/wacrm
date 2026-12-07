import { defineConfig } from '@playwright/test'
const phase = process.env.FIX01_PHASE
export default defineConfig({
  testDir: '.', testMatch: phase === 'Y' ? 'y-flag-off.spec.mjs' : phase === 'Z' ? 'z-confirm.spec.mjs' : phase === 'A' ? 'a-gates.spec.mjs' : phase === 'C' ? 'c-payment-pending.spec.mjs' : (phase === 'F' || phase === 'G' || phase === 'N') ? 'f-corrections.spec.mjs' : 'b-flow.spec.mjs',
  timeout: 180_000, retries: 0, workers: 1, fullyParallel: false,
  reporter: [['list'], ['html', { outputFolder: `playwright-report-${phase}`, open: 'never' }]],
  outputDir: `test-results-${phase}`,
  use: { baseURL: 'http://127.0.0.1:3100', trace: 'retain-on-failure', screenshot: 'only-on-failure',
    viewport: { width: 1600, height: 950 }, locale: 'es-PE' },
})
