import { defineConfig, devices } from '@playwright/test';

const baseURL = (process.env.BASE_URL || 'http://localhost:4173').replace(/\/+$/, '');
const isCI = Boolean(process.env.CI);
const startLocalServer = process.env.TEST_LOCAL === 'true';

export default defineConfig({
  testDir: './tests',
  fullyParallel: true,
  forbidOnly: isCI,
  retries: isCI ? 2 : 0,
  workers: isCI ? 2 : undefined,
  timeout: 30_000,
  expect: {
    timeout: 10_000
  },
  reporter: [
    ['list'],
    ['html', { outputFolder: 'playwright-report', open: 'never' }],
    ['json', { outputFile: 'test-results/results.json' }]
  ],
  use: {
    baseURL,
    trace: 'retain-on-failure',
    screenshot: 'only-on-failure',
    video: 'retain-on-failure',
    actionTimeout: 10_000,
    navigationTimeout: 20_000
  },
  projects: [
    {
      name: 'chromium',
      use: { ...devices['Desktop Chrome'] }
    }
  ],
  webServer: startLocalServer
    ? {
        command: 'npm --prefix ../app run preview',
        url: 'http://localhost:4173',
        reuseExistingServer: !isCI,
        timeout: 60_000
      }
    : undefined
});
