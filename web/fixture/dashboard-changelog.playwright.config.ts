import { defineConfig, devices } from "@playwright/test";

export default defineConfig({
  testDir: ".",
  testMatch: "dashboard-changelog.live.spec.ts",
  use: {
    ...devices["Desktop Chrome"],
    ignoreHTTPSErrors: true,
    timezoneId: "UTC",
  },
});
