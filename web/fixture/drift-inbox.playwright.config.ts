import { defineConfig, devices } from "@playwright/test";

export default defineConfig({
  testDir: ".",
  testMatch: "drift-inbox.spec.ts",
  outputDir: process.env.BIND_DRIFT_RESULTS ?? "../test-results/drift-inbox",
  timeout: 60_000,
  use: { ignoreHTTPSErrors: true, timezoneId: "UTC", trace: "retain-on-failure" },
  projects: [
    { name: "chromium", use: { ...devices["Desktop Chrome"] } },
    { name: "webkit", use: { ...devices["Desktop Safari"] } },
  ],
});
