import { defineConfig } from '@playwright/test'
export default defineConfig({
  testDir: '.', testMatch: 'qa.spec.mjs',
  timeout: 420_000, retries: 0, workers: 1, fullyParallel: false,
  expect: { timeout: 20_000 },
  reporter: [['list'], ['json', { outputFile: 'results/playwright.json' }]],
  outputDir: 'results/traces',
  use: {
    baseURL: 'http://127.0.0.1:3100', trace: 'retain-on-failure', screenshot: 'only-on-failure', viewport: { width: 1600, height: 1000 }, locale: 'es-PE', timezoneId: 'Asia/Tokyo',
    launchOptions: { args: ['--use-fake-device-for-media-stream', '--use-fake-ui-for-media-stream', `--use-file-for-fake-audio-capture=${process.env.FAKE_MIC}`] },
  },
})
