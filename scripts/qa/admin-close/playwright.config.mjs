import { defineConfig } from '@playwright/test'
export default defineConfig({
  testDir: '.', testMatch: 'admin-close.spec.mjs',
  timeout: 180_000, retries: 0, workers: 1, fullyParallel: false,
  reporter: [['list'], ['html', { outputFolder: 'playwright-report', open: 'never' }]],
  outputDir: 'test-results',
  use: { baseURL: 'http://127.0.0.1:3100', trace: 'retain-on-failure', screenshot: 'only-on-failure', viewport: { width: 1600, height: 950 }, locale: 'es-PE' },
})
