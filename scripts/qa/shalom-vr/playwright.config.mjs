import { defineConfig } from '@playwright/test'
const name = process.env.VR_RUN ?? 'run'
export default defineConfig({
  testDir: '.', testMatch: '*.spec.mjs',
  timeout: 240_000, retries: 0, workers: 1, fullyParallel: false,
  reporter: [['list'], ['json', { outputFile: `../../../qa-results/${name}.json` }]],
  outputDir: `../../../qa-results/${name}-artifacts`,
  use: { baseURL: 'http://127.0.0.1:3100', trace: 'retain-on-failure', screenshot: 'only-on-failure', viewport: { width: 1600, height: 1400 }, locale: 'es-PE' },
})
