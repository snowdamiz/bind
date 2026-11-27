import { defineConfig, devices } from "@playwright/test";

const fixturePort = Number(process.env.BIND_E2E_BASE_PORT ?? "4173");
if (!Number.isInteger(fixturePort) || fixturePort < 1 || fixturePort >= 65535) {
  throw new Error("BIND_E2E_BASE_PORT must be an integer from 1 to 65534.");
}
const noApiPort = fixturePort + 1;
export const FIXTURE_URL = `http://127.0.0.1:${fixturePort}`;
export const REAL_API_URL = `http://127.0.0.1:${noApiPort}`;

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
      command: `vite build --mode fixture --outDir dist-fixture && vite preview --mode fixture --outDir dist-fixture --host 127.0.0.1 --port ${fixturePort} --strictPort`,
      url: FIXTURE_URL,
      reuseExistingServer: false,
    },
    {
      command: `vite preview --host 127.0.0.1 --port ${noApiPort} --strictPort`,
      url: REAL_API_URL,
      reuseExistingServer: false,
    },
  ],
});
