export default {
  testDir: '.',
  workers: 1, // one database per run
  retries: 0,
  forbidOnly: true,
  timeout: ['volume', 'perf'].includes(process.env.QA_SUITE) ? 600_000 : 120_000,
  expect: { timeout: 20_000 },
  outputDir: '/qa/out/test-results',
  reporter: [['list'], ['json', { outputFile: '/qa/out/results.json' }]],
  use: {
    baseURL: 'http://app:3000',
    viewport: { width: 1440, height: 900 },
    // Never: images, traces and videos can carry credentials or session data and cannot be checked automatically.
    screenshot: 'off',
    trace: 'off',
    video: 'off',
    // Plain http on internal names: without this the browser withholds secure-context APIs the app uses.
    launchOptions: { args: ['--unsafely-treat-insecure-origin-as-secure=http://app:3000,http://gw:8000'] },
  },
}
