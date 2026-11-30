import { defineConfig } from '@playwright/test'

export default defineConfig({ testDir: '.', testMatch: '*.spec.mjs', workers: 1, retries: 0, timeout: 600_000, reporter: 'list', outputDir: '/tmp/pw' })
