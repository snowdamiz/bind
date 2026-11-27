import { defineConfig } from "@playwright/test";
import { fileURLToPath } from "node:url";
import base from "../../../playwright.config";

const port = Number(process.env.BIND_ALERT_LIST_PORT ?? "4383");
export default defineConfig({
  ...base,
  metadata: { alertListFixture: true },
  testDir: fileURLToPath(new URL("../../../e2e", import.meta.url)),
  testMatch: "primitive-alert_list.spec.ts",
  use: { ...base.use, baseURL: `http://127.0.0.1:${port}` },
  webServer: {
    command: `vite --mode fixture --host 127.0.0.1 --port ${port} --strictPort`,
    url: `http://127.0.0.1:${port}`,
    reuseExistingServer: false,
    cwd: fileURLToPath(new URL("../../..", import.meta.url)),
  },
});
