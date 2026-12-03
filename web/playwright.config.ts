import { tmpdir } from "node:os";
import { join } from "node:path";
import { defineConfig, devices } from "@playwright/test";

const fixturePort = Number(process.env.BIND_E2E_BASE_PORT ?? "4173");
if (!Number.isInteger(fixturePort) || fixturePort < 1 || fixturePort >= 65532) {
  throw new Error("BIND_E2E_BASE_PORT must be an integer from 1 to 65531.");
}
const noApiPort = fixturePort + 1;
const sitePort = fixturePort + 2;
const waitlistPort = fixturePort + 3;
export const FIXTURE_URL = `http://127.0.0.1:${fixturePort}`;
export const REAL_API_URL = `http://127.0.0.1:${noApiPort}`;
export const SITE_URL = `http://127.0.0.1:${sitePort}`;
export const WAITLIST_SITE_URL = `http://127.0.0.1:${waitlistPort}`;
// No Formspree form has this ID. The tests answer its POST themselves, so nothing reaches Formspree.
export const WAITLIST_FORM_ID = "e2eFixtureForm";
// The site built with that ID, outside the checkout so that nothing deploys it or reads it as source.
export const WAITLIST_DIST = join(tmpdir(), `dipper-site-waitlist-${fixturePort}`);

const browsers = [
  ["chromium", devices["Desktop Chrome"]],
  ["webkit", devices["Desktop Safari"]],
] as const;

export default defineConfig({
  fullyParallel: true,
  forbidOnly: Boolean(process.env.CI),
  retries: 0,
  reporter: [["list"], ["html", { open: "never" }]],
  use: { trace: "retain-on-failure" },
  projects: browsers.flatMap(([name, device]) => [
    { name, testDir: "e2e", use: { ...device, baseURL: FIXTURE_URL } },
    { name: `site-${name}`, testDir: "site/e2e", use: { ...device, baseURL: SITE_URL } },
  ]),
  webServer: [
    {
      command: `vite preview --mode fixture --host 127.0.0.1 --port ${fixturePort} --strictPort`,
      url: FIXTURE_URL,
      reuseExistingServer: false,
    },
    {
      command: `vite preview --host 127.0.0.1 --port ${noApiPort} --strictPort`,
      url: REAL_API_URL,
      reuseExistingServer: false,
    },
    {
      // Under an AI agent, astro preview moves itself to the background and exits unless told not to.
      command: `astro preview --root site --ignore-lock --host 127.0.0.1 --port ${sitePort}`,
      url: SITE_URL,
      reuseExistingServer: false,
    },
    {
      // The site again, built with a waitlist form. site/dist stays the default build.
      command: `astro build --root site --outDir ${JSON.stringify(WAITLIST_DIST)} && astro preview --root site --outDir ${JSON.stringify(WAITLIST_DIST)} --ignore-lock --host 127.0.0.1 --port ${waitlistPort}`,
      env: { PUBLIC_WAITLIST_FORM_ID: WAITLIST_FORM_ID },
      url: WAITLIST_SITE_URL,
      reuseExistingServer: false,
    },
  ],
});
