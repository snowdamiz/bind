import { defineConfig } from "@playwright/test";
import base from "../../../playwright.config";

const port = Number(process.env.BIND_E2E_BASE_PORT ?? "4273");
const url = `http://127.0.0.1:${port}`;

export default defineConfig({
  ...base,
  testDir: "../../../e2e",
  testMatch: "primitive-note.spec.ts",
  use: { ...base.use, baseURL: url },
  webServer: {
    command: `vite --mode fixture --host 127.0.0.1 --port ${port} --strictPort`,
    cwd: new URL("../../..", import.meta.url).pathname,
    url,
    reuseExistingServer: false,
  },
});
