import { defineConfig, devices } from "@playwright/test";

export const FIXTURE_URL = "http://127.0.0.1:4173";
export const REAL_API_URL = "http://127.0.0.1:4174";

export default defineConfig({
  testDir: "e2e",
  fullyParallel: true,
  forbidOnly: Boolean(process.env.CI),
  retries: 0,
  reporter: [["list"], ["html", { open: "never" }]],
  use: { baseURL: FIXTURE_URL, trace: "retain-on-failure" },
  projects: [
    { name: "chromium", use: { ...devices["Desktop Chrome"] } },
    { name: "webkit", use: { ...devices["Desktop Safari"] } },
  ],
  webServer: [
    {
      command: "vite preview --mode fixture --host 127.0.0.1 --port 4173 --strictPort",
      url: FIXTURE_URL,
      reuseExistingServer: false,
    },
    {
      command: "vite preview --host 127.0.0.1 --port 4174 --strictPort",
      url: REAL_API_URL,
      reuseExistingServer: false,
    },
  ],
});
